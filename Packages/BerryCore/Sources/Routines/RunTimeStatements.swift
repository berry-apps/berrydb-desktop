import BerryDriverKit

/// Every way in which a routine runs a statement that its text does not show.
/// This is the only list of them. An EXECUTE that is not known to be something
/// else counts as one: a routine said to hide a statement is looked at by a
/// person, one that is wrongly said to be read in full is not.
///
/// PostgreSQL: https://www.postgresql.org/docs/current/plpgsql-statements.html#PLPGSQL-STATEMENTS-EXECUTING-DYN,
/// https://www.postgresql.org/docs/current/functions-xml.html#FUNCTIONS-XML-MAPPING,
/// https://www.postgresql.org/docs/current/dblink.html,
/// https://www.postgresql.org/docs/current/tablefunc.html,
/// https://www.postgresql.org/docs/current/textsearch-features.html.
/// MySQL and MariaDB: https://dev.mysql.com/doc/refman/8.4/en/sql-prepared-statements.html,
/// https://dev.mysql.com/doc/refman/8.4/en/sys-execute-prepared-stmt.html,
/// https://mariadb.com/kb/en/execute-immediate/.
/// SQL Server: https://learn.microsoft.com/en-us/sql/t-sql/language-elements/execute-transact-sql,
/// https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/sp-executesql-transact-sql,
/// https://learn.microsoft.com/en-us/sql/t-sql/functions/openquery-transact-sql.
/// https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/sp-send-dbmail-transact-sql,
/// https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/sp-add-jobstep-transact-sql,
/// https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/xp-cmdshell-transact-sql,
/// https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/sp-execute-remote-azure-sql-database.
/// A trigger of SQLite has no statement for it
/// (https://www.sqlite.org/lang_createtrigger.html), only functions that an
/// extension adds.
enum RunTimeStatements {
    enum Execution: Equatable {
        /// Runs a text. It is the whole statement when a string stands at the
        /// place and `RoutineTokens.isWhole` says so.
        case runs(textAt: Int?)
        /// `EXEC ('…') AT server` runs the texts between the places on another
        /// server.
        case runsElsewhere(textsIn: Range<Int>)
        /// Runs the routine whose name stands at the place.
        case calls(nameAt: Int)
        /// `EXECUTE AS OWNER` says whose rights count.
        case setsRights
    }

    /// A function or procedure that runs a text which it is given.
    enum Runner {
        /// Its first argument is a statement for this database.
        case here
        /// Which argument it is, or where it runs, is not told.
        case unclear
        /// On another server, or as a command of the system. A name in the text
        /// is of no table here.
        case elsewhere
    }

    /// What the EXEC, EXECUTE or PREPARE at `index` does. Nil when the word is
    /// none of them for the engine.
    /// - Parameter isTriggerHead: `tokens` are a CREATE TRIGGER of PostgreSQL,
    ///   which names its function with EXECUTE FUNCTION, or with the older
    ///   EXECUTE PROCEDURE
    ///   (https://www.postgresql.org/docs/current/sql-createtrigger.html).
    static func execution(at index: Int, in tokens: RoutineTokens, isTriggerHead: Bool) -> Execution? {
        let next = tokens.word(index + 1)
        switch (tokens.driver, tokens.word(index)) {
        case (.postgres, "EXECUTE"):
            if isTriggerHead, next == "FUNCTION" || next == "PROCEDURE" { return .calls(nameAt: index + 2) }
            return .runs(textAt: tokens.isSign("(", at: index + 1) ? index + 2 : index + 1)
        case (.mysql, "EXECUTE"):
            guard next == "IMMEDIATE" else { return .runs(textAt: nil) }
            return .runs(textAt: tokens.isSign("(", at: index + 2) ? index + 3 : index + 2)
        case (.mysql, "PREPARE"):
            return tokens.word(index + 2) == "FROM" ? .runs(textAt: index + 3) : nil
        case (.sqlserver, "EXEC"), (.sqlserver, "EXECUTE"):
            if next == "AS" { return .setsRights }
            if tokens.isSign("(", at: index + 1) {
                // Without its end it is not known whether AT follows.
                guard let close = tokens.closings[index + 1] else { return .runs(textAt: nil) }
                // `AS USER = 'clerk'` can stand before it.
                let hasUser = tokens.word(close + 1) == "AS" && tokens.isSign("=", at: close + 3)
                let isElsewhere = tokens.word(hasUser ? close + 5 : close + 1) == "AT"
                return isElsewhere ? .runsElsewhere(textsIn: index + 2..<close) : .runs(textAt: index + 2)
            }
            // `EXEC @status = dbo.close_month` keeps what the procedure returns.
            let keepsStatus = tokens.isVariable(index + 1) && tokens.isSign("=", at: index + 2)
            let name = keepsStatus ? index + 3 : index + 1
            return !tokens.isVariable(name) && tokens.isName(name) ? .calls(nameAt: name) : .runs(textAt: nil)
        default:
            return nil
        }
    }

    /// Nil for a name that runs no text, as far as it is known.
    static func runner(_ name: String, driver: DriverID) -> Runner? {
        let name = name.uppercased()
        switch driver {
        case .mysql: return name == "EXECUTE_PREPARED_STMT" ? .here : nil
        case .sqlserver:
            if SQLReadProof.remoteCalls.contains(name) || commandsElsewhere.contains(name) { return .elsewhere }
            return statementProcedures.contains(name) ? .here : unclearProcedures.contains(name) ? .unclear : nil
        case .postgres, .sqlite, .libsql:
            if tableReaders.contains(where: { name.hasPrefix($0) }) { return .unclear }
            guard SQLReadProof.takesQueryText(name) else { return nil }
            // It can lead back to this server, which the text does not tell.
            if name.hasPrefix("DBLINK") { return .elsewhere }
            return statementFunctions.contains { name.hasPrefix($0) } ? .here : .unclear
        default: return nil
        }
    }

    /// Whether a write can name the call as its target, as in
    /// `INSERT INTO OPENQUERY(…)`.
    static func isTarget(_ name: String, driver: DriverID) -> Bool {
        driver == .sqlserver && SQLReadProof.remoteCalls.contains(name.uppercased())
    }

    /// Those of `SQLReadProof.takesQueryText` that run it in this database.
    private static let statementFunctions = ["TS_STAT", "TS_REWRITE", "CONNECTBY", "CROSSTAB", "QUERY_TO_XML"]
    /// They read the table, or every table of the schema, that a text names.
    private static let tableReaders = ["TABLE_TO_XML", "SCHEMA_TO_XML", "DATABASE_TO_XML"]

    private static let statementProcedures: Set<String> = [
        "SP_EXECUTESQL", "SP_EXECUTE", "SP_PREPARE", "SP_PREPEXEC", "SP_PREPEXECRPC", "SP_CURSOROPEN", "SP_CURSORPREPARE",
        "SP_CURSORPREPEXEC", "SP_CURSOREXECUTE",
    ]
    /// `sp_MSforeachtable` and `sp_MSforeachdb` have no documentation.
    private static let unclearProcedures: Set<String> = ["SP_SEND_DBMAIL", "SP_ADD_JOBSTEP", "SP_MSFOREACHTABLE", "SP_MSFOREACHDB"]
    private static let commandsElsewhere: Set<String> = ["SP_EXECUTE_REMOTE", "XP_CMDSHELL"]
}
