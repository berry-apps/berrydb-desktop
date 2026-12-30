import BerryDriverKit

/// What `SQLSecretRedactor.removingAccounts(routine:driver:)` made of a text.
public enum AccountRemoval: Sendable, Equatable {
    /// None stands at a place that is read. The text stays as it was. It does
    /// not say that the text is free of accounts: one can stand in a comment, in
    /// a text in quotes that is no statement, or in a form that is not known.
    case noneNamed
    /// `names` are those that were found, each once, without quotes and without
    /// the host of MySQL. Other accounts can still be in `text`, and so can one
    /// of `names`, in code as the name of something else or in quotes.
    case removed(text: String, names: [String])
    /// One is named, or can be, where it cannot be taken out for certain: a
    /// part of the name or of its statement is only known when the routine
    /// runs, or a text in quotes can be a statement as well as a sentence.
    case uncertain
}

extension SQLSecretRedactor {
    /// Stands where an account was. No engine takes it for a name.
    public static let accountPlaceholder = "<account left out>"

    /// Takes accounts out of the text of a function, procedure or trigger, the
    /// whole statement or its body alone, for a document that is handed to
    /// people who should not learn which accounts a server has.
    ///
    /// It takes out the names that stand where the syntax of the engine names an
    /// account, and nothing where that is in doubt:
    /// - DEFINER of MySQL and MariaDB, EXECUTE AS and SETUSER of SQL Server,
    ///   OWNER TO, SET ROLE, SESSION AUTHORIZATION, AUTHORIZATION, GRANT, REVOKE,
    ///   DENY, and what creates, changes or drops an account or a role;
    /// - a text that is compared with the account of the session, as in
    ///   `CURRENT_USER = 'x'`, or with the name in a catalog of accounts;
    /// - the functions that ask for a role, for its rights or for a login,
    ///   `regrole`, `KILL USER`, the account of a replica, a credential or a job.
    ///
    /// In code each of these places is read. A text in quotes is changed only
    /// where it is itself read as a statement, since a routine can run it, and
    /// the statement names an account at that very place. It is read as one when
    /// it begins as a statement does and goes on as one behind the name: with an
    /// option, a separator, another statement or a further piece that is joined
    /// to it. Every other text in quotes stays as it is, whatever names, lists or
    /// patterns it holds: `'run by jane'`, `'app, pg_temp'`, `LIKE 'clerk%'`. So
    /// does a message behind PRINT, RAISERROR, RAISE or MESSAGE_TEXT, which never
    /// runs.
    ///
    /// Each name that was found is then taken out as a whole word wherever it
    /// stands in a comment of the code, and so is the short name behind a domain:
    /// `jane` of `CORP\jane`. Names that every server has stay there, such as
    /// `dbo`, `root` and `public`, and so do names of a single character and
    /// hints for the optimizer, which name tables.
    ///
    /// So other accounts can remain. For example one in a sentence, one that is
    /// named only in a comment, in `= ANY (…)`, in a catalog that is joined with
    /// other tables or changed by UPDATE, in a column that is none of the names
    /// of a catalog, such as `grantee`, `tableowner` and `viewowner`, in a
    /// connection string or OPENROWSET, or as an argument of a procedure that is
    /// not known. A name with letters outside of ASCII is found once more only in
    /// the same case.
    ///
    /// `uncertain`, with nothing changed, when
    /// - a name is put together while the routine runs, as in
    ///   `'SET ROLE ' || who`;
    /// - a text in quotes ends behind the name, as `'CREATE USER x'` does, which
    ///   can be a sentence as well, or is written like one: `'Create user x, …'`;
    /// - a word that is not known here stands behind the name in such a text;
    /// - a piece whose beginning is only known when the routine runs can name an
    ///   account, as in `@s + ' TO x'`. Left out are the words that are usual
    ///   elsewhere: FROM, which can end a REVOKE, RENAME TO, and `USER =` of a
    ///   replica of MySQL;
    /// - a procedure of SQL Server takes it as an argument, as
    ///   `sp_addrolemember` does;
    /// - a body in another language holds one. Such a body has to come with its
    ///   CREATE, which says the language: alone it is read as SQL;
    /// - a quote never closes.
    ///
    /// Passwords stay: see `redact(routine:driver:)`.
    public static func removingAccounts(routine text: String, driver: DriverID) -> AccountRemoval {
        RoutineAccounts.removed(from: text, driver: driver)
    }
}

/// Finds where the statements of a routine name an account. It reads the tokens
/// of the lexer, so a word in a comment is none until a statement has named it.
struct RoutineAccounts {
    private typealias Token = SQLStatementClassifier.Token

    private struct Found {
        /// Of each name in the bytes of the whole text, with its quotes and its
        /// host.
        var ranges: [Range<Int>] = []
        var names: [String] = []
        /// An account can stand somewhere, and nothing tells where.
        var isUnclear = false
        /// What is searched for the names.
        var passages: [Passage] = []

        mutating func add(_ other: Found) {
            ranges += other.ranges
            names += other.names
            isUnclear = isUnclear || other.isUnclear
            passages += other.passages
        }
    }

    /// What is taken out of a text.
    private struct Reading: Equatable {
        /// In order, and none over another one.
        var ranges: [Range<Int>] = []
        var names: [String] = []
    }

    /// How a text is read.
    private struct Rules {
        let driver: DriverID
        /// Whether a backslash escapes in every literal, as on MySQL.
        let escapes: Bool

        func lex(_ text: String) -> SQLLexResult {
            guard driver == .mysql, !escapes else { return SQLLexer.lex(text, driver: driver) }
            return SQLLexer.readings(text, driver: driver, noBackslashEscapes: true).readings[0]
        }
    }

    private let excerpt: Excerpt
    private let source: String
    private let rules: Rules
    private var driver: DriverID { rules.driver }
    private let tokens: [Token]
    /// Where a further statement of SQL Server begins without a `;`.
    private let boundaries: Set<Int>
    /// Whether this is a text in quotes, which can be a sentence. In it an
    /// account is read by `account(at:)`.
    private let isLiteral: Bool
    /// How many texts in quotes stand around this one.
    private let nesting: Int
    private let joiningCommas: Set<Int>
    /// By the token that opens it, so that each is looked through once however
    /// deep one stands in another.
    private let groups: [Int: Group]
    /// The first token of the statement that is read, such as the one behind
    /// THEN.
    private var start = 0
    /// The first token from there on that is no hole.
    private var known = 0
    /// Whether the statement had an UPDATE until here.
    private var hasUpdate = false
    /// The CREATE, ALTER or DROP of an account in this statement.
    private var principal: Int?
    /// Whether this statement creates or changes a credential of SQL Server.
    private var isCredential = false
    /// Whether this statement calls a procedure of SQL Server.
    private var isCall = false
    /// Whether this statement starts or sets up the replication of MySQL.
    private var isReplication = false
    /// Whether this text in quotes has the words and signs of a statement.
    private var isCode = false
    /// Whether the whole statement reads a catalog of PostgreSQL.
    private let readsPostgresCatalog: Bool
    /// Texts in quotes that are read already, or are a name.
    private var isRead: Set<Int> = []
    private var found = Found()

    /// What stands in a pair of parentheses.
    private struct Group {
        /// Nil when it never closes.
        var close: Int?
        /// Those of the group itself, and not of one inside of it.
        var commas: [Int] = []
    }

    // MARK: A whole text

    static func removed(from text: String, driver: DriverID) -> AccountRemoval {
        switch driver {
        case .postgres, .mysql, .sqlserver: break
        // The others have no accounts, or no routines.
        default: return .noneNamed
        }
        guard SQLSecretRedactor.mentions(hints, in: text) else { return .noneNamed }
        let whole = Excerpt(text)
        guard let found = reading(of: whole, by: Rules(driver: driver, escapes: driver == .mysql)) else { return .uncertain }
        if driver == .mysql {
            let (readings, areProven) = SQLLexer.readings(text, driver: driver)
            var steps = 0
            guard areProven else { return .uncertain }
            // By `NO_BACKSLASH_ESCAPES` a literal can end somewhere else.
            if readings[0].hazards.contains(.backslash), SQLStatementClassifier.isAmbiguous(readings[0], driver: driver, steps: &steps) {
                let rules = Rules(driver: driver, escapes: false)
                // The server has parsed the text, so each quote in it closes.
                if !rules.lex(text).hazards.contains(.unterminated) {
                    guard reading(of: whole, by: rules) == found else { return .uncertain }
                }
            }
        }
        guard !found.ranges.isEmpty else { return .noneNamed }

        var made: [UInt8] = [], end = 0
        for range in found.ranges {
            made += whole.bytes[end..<range.lowerBound]
            made += Array(SQLSecretRedactor.accountPlaceholder.utf8)
            end = range.upperBound
        }
        made += whole.bytes[end...]
        return .removed(text: String(decoding: made, as: UTF8.self), names: found.names)
    }

    /// Nil when it is not certain.
    private static func reading(of whole: Excerpt, by rules: Rules) -> Reading? {
        let found = accounts(in: whole, by: rules, isLiteral: false, nesting: 0)
        guard !found.isUnclear else { return nil }
        guard !found.ranges.isEmpty else { return Reading() }

        let search = NameSearch(found.names)
        var ranges = found.ranges
        for passage in found.passages {
            let places = search.places(in: passage)
            // Another language has other quotes and comments, so nothing tells
            // whether the name is code there.
            if passage.isOtherLanguage, !places.isEmpty { return nil }
            ranges += places
        }
        var seen: Set<String> = []
        let names = found.names.filter { seen.insert($0).inserted }
        return Reading(ranges: SQLSecretRedactor.merged(ranges), names: names)
    }

    /// One of these stands in every text that names an account. `mentions` does
    /// not find a word with an underscore.
    private static let hints: [StaticString] = [
        "authorization", "config", "credential", "definer", "deny", "exec", "grant", "group", "login", "member", "owned", "owner", "policy",
        "principal", "privilege", "regrole", "revoke", "role", "rolname", "usename", "user",
    ]

    private static func accounts(in excerpt: Excerpt, by rules: Rules, isLiteral: Bool, nesting: Int) -> Found {
        var found = Found()
        let source = excerpt.text
        let isHinted = SQLSecretRedactor.mentions(hints, in: source)
        // A piece such as `@s + ' TO x'` has none of the words by itself.
        guard !isLiteral || isHinted || source.unicodeScalars.first == Excerpt.hole else { return found }
        let lexed = rules.lex(source)
        if !isLiteral {
            // A comment can stand in front of the statement that names the
            // account, or in a body that names none.
            let tokens = lexed.statements.flatMap { $0.tokens.map(\.range) }
            found.passages = SQLSecretRedactor.gaps(between: tokens, in: source, over: source.startIndex..<source.endIndex)
                .map { bytes(of: $0, in: source) }.filter { !excerpt.holdsHint(in: $0) }.map { Passage(excerpt: excerpt, range: $0) }
            guard isHinted else { return found }
        }
        guard nesting <= PostgresRoutineText.mostNested, isLiteral || !lexed.hazards.contains(.unterminated) else {
            found.isUnclear = true
            return found
        }
        for statement in lexed.statements where !found.isUnclear {
            var part = RoutineAccounts(statement, in: excerpt, source, by: rules, isLiteral: isLiteral, nesting: nesting)
            part.run()
            found.add(part.found)
        }
        return found
    }

    private init(_ statement: SQLStatementTokens, in excerpt: Excerpt, _ source: String, by rules: Rules, isLiteral: Bool, nesting: Int) {
        self.excerpt = excerpt
        self.source = source
        self.rules = rules
        self.isLiteral = isLiteral
        self.nesting = nesting
        // On the other engines a boundary says no more than that a text is unusual.
        let starts = Set(rules.driver == .sqlserver ? statement.transactSQLBoundaries : [])
        var tokens: [Token] = [], boundaries: Set<Int> = []
        for (index, token) in statement.tokens.enumerated() {
            if starts.contains(index) { boundaries.insert(tokens.count) }
            switch token.kind {
            // The opener stands between DEFINER and the words around it.
            case .executableComment: continue
            // An editor can leave a space that is not ASCII.
            case .punctuation(let sign) where sign.properties.isWhitespace || sign == "\u{200B}" || sign == "\u{FEFF}": continue
            default: tokens.append(Token(token, in: source))
            }
        }
        self.tokens = tokens
        self.boundaries = boundaries
        joiningCommas = SQLSecretRedactor.concatenatingCommas(tokens)
        groups = Self.groups(of: tokens)
        readsPostgresCatalog = rules.driver == .postgres && tokens.contains { $0.word?.hasPrefix("PG_") == true }
    }

    private static func groups(of tokens: [Token]) -> [Int: Group] {
        var groups: [Int: Group] = [:], open: [Int] = []
        for (index, token) in tokens.enumerated() {
            switch token.kind {
            case .punctuation("("):
                groups[index] = Group()
                open.append(index)
            case .punctuation(")"):
                if let last = open.popLast() { groups[last]?.close = index }
            case .punctuation(","):
                if let last = open.last { groups[last]?.commas.append(index) }
            default:
                continue
            }
        }
        return groups
    }

    // MARK: Statements

    /// The words that a statement in quotes begins with.
    private static let openings: Set<String> = [
        "ALTER", "BEGIN", "CALL", "CHANGE", "COMMENT", "CREATE", "DECLARE", "DEFINER", "DELETE", "DENY", "DO", "DROP", "EXEC", "EXECUTE",
        "GRANT", "IF", "INSERT", "KILL", "MERGE", "OWNER", "PERFORM", "REASSIGN", "RENAME", "REVOKE", "SECURITY", "SELECT", "SET", "SETUSER", "SHOW",
        "START", "UPDATE", "USE", "WITH",
    ]
    /// Behind these a statement begins without a `;`.
    private static let introductions: Set<String> = ["ATOMIC", "BEGIN", "DO", "ELSE", "LOOP", "THEN"]

    private mutating func run() {
        guard !tokens.isEmpty else { return }
        begin(at: 0)
        if isLiteral {
            guard beginsAsStatement else { return }
            isCode = readsAsCode
        }
        let routine = driver == .postgres
            ? PostgresRoutineText(tokens.lazy.map { SQLToken(kind: $0.kind, range: $0.range, depth: $0.depth) }, in: source) : nil
        for index in tokens.indices {
            guard !found.isUnclear else { return }
            // `@s + ' ADD MEMBER x'` goes on with a statement that is not known.
            if boundaries.contains(index), !isHole(start) || word(index + 1) != "MEMBER" { begin(at: index) }
            switch tokens[index].kind {
            case .word:
                guard let word = tokens[index].word else { continue }
                if driver == .sqlserver, Self.transactSQLStarts.contains(word) { forgetStatement() }
                if word == "UPDATE" { hasUpdate = true }
                read(word, at: index)
                if Self.introductions.contains(word) { begin(at: index + 1) }
            case .string, .dollarBody, .quotedIdentifier:
                guard isText(index) else {
                    readColumn(plain(index).uppercased(), at: index)
                    continue
                }
                if routine?.body == .text(index) {
                    readBody(at: index, language: routine?.language)
                } else {
                    readText(at: index)
                }
            default:
                continue
            }
        }
    }

    /// Words that a further piece of a statement begins with, and statements that
    /// name no account.
    private static let pieces: Set<String> = [
        "ADD", "ANALYZE", "AND", "AS", "AUTHORIZATION", "BACKUP", "CLUSTER", "COPY", "CROSS", "DBCC", "DESCRIBE", "DISABLE", "ENABLE", "EXPLAIN",
        "FOR", "FROM", "FULL", "GRANTED", "GROUP", "HAVING", "IN", "INNER", "INTO", "JOIN", "LEFT", "LIMIT", "LISTEN", "LOCK", "MASTER_USER",
        "NOTIFY", "ON", "OPTIMIZE", "OPTIONS", "OR", "ORDER", "OWNED", "PRIVILEGE_CHECKS_USER", "REFRESH", "REINDEX", "REPLACE", "RESTORE",
        "RETURNING", "RIGHT", "SERVER", "SOURCE_USER", "TO", "TRUNCATE", "UNION", "USING", "VACUUM", "VALUES", "WHERE",
    ]
    /// One of these stands in most statements that have no sign in them.
    private static let structure: Set<String> = [
        "AS", "BY", "DATABASE", "FROM", "FUNCTION", "INDEX", "INTO", "JOIN", "LOGIN", "ON", "PROCEDURE", "ROLE", "SCHEMA", "SELECT", "SEQUENCE",
        "SET", "TABLE", "TO", "TRIGGER", "USER", "VALUES", "VIEW", "WHERE",
    ]

    /// Whether this text in quotes begins as a statement does or, behind something
    /// that is only known when the routine runs, as a piece of one. `': no access
    /// for login '` does not.
    private var beginsAsStatement: Bool {
        guard isHole(0) else { return word(0).map { Self.openings.contains($0) } == true }
        guard known < tokens.count else { return false }
        switch tokens[known].kind {
        case .word: return tokens[known].word.map { Self.openings.contains($0) || Self.pieces.contains($0) } == true
        case .punctuation(let sign): return "(),=.".unicodeScalars.contains(sign)
        case .string, .quotedIdentifier, .dollarBody: return true
        default: return false
        }
    }

    /// Whether this text in quotes, which begins as a statement, has more of one.
    /// A sentence can begin with the same words: `grant more rights`,
    /// `Create user failed`.
    private var readsAsCode: Bool {
        let first = known
        guard tokens[first].word != nil else { return true }
        let written = tokens[first].text(in: source)
        if written.first?.isUppercase == true, written.contains(where: \.isLowercase) {
            return tokens[first...].contains { $0.kind == .punctuation("=") || $0.kind == .punctuation("*") }
        }
        return tokens.count - first <= 2 || tokens[(first + 1)...].contains { token in
            switch token.kind {
            case .word: token.word.map { Self.structure.contains($0) } == true
            case .punctuation(let sign): "=(*;".unicodeScalars.contains(sign)
            case .string, .quotedIdentifier, .dollarBody: true
            default: false
            }
        }
    }

    private mutating func begin(at index: Int) {
        start = index
        known = index
        while isHole(known) { known += 1 }
        hasUpdate = false
        forgetStatement()
    }

    /// The body of a procedure of SQL Server has no boundaries, so each word
    /// that begins a statement ends what is known of the one before. The words
    /// are reserved. Those that can stand inside of a statement about an account
    /// are left out: CREATE, ALTER and DROP are read by `readPrincipal`.
    private static let transactSQLStarts = StatementBoundaryScanner.transactSQLStatementStarters
        .subtracting(["ADD", "ALTER", "CREATE", "DROP", "WITH"])

    private mutating func forgetStatement() {
        principal = nil
        isCredential = false
        isCall = false
        isReplication = false
    }

    /// Whether the statement begins with one of `words`, or with something that
    /// is only known when the routine runs.
    private func begins(with words: String...) -> Bool { isHole(start) || word(start).map({ words.contains($0) }) == true }

    private mutating func read(_ word: String, at index: Int) {
        switch driver {
        case .sqlserver: readTransactSQL(word, at: index)
        case .mysql: readMySQL(word, at: index)
        default: readPostgres(word, at: index)
        }
        switch word {
        case "GRANT", "REVOKE", "DENY": readGrant(word, at: index)
        case "ALTER", "CREATE", "DROP", "RENAME": readPrincipal(at: index)
        case "TO" where isHole(start) && (index == known || self.word(known) == "ON" && tokens[index].depth == tokens[known].depth):
            readEndOfGrant(from: index + 1)
        default: break
        }
        readComparison(word, at: index)
        readColumn(word, at: index)
    }

    /// `@s + ' TO x'` and `@s + ' ON t TO x'` can end a GRANT. A value alone, as in
    /// `a || ' to ' || b`, is more often a message.
    private mutating func readEndOfGrant(from index: Int) {
        var place = index
        while isUnknown(place), isPunctuation(place + 1, ",") { place += 2 }
        if driver == .postgres, word(place) == "GROUP" { place += 1 }
        guard place < tokens.count, !isUnknown(place) else { return }
        // `' to the archive'`
        let what = operand(at: place)
        switch what {
        case .name, .unclear: if goesOn(behind: what, at: place) != false { found.isUnclear = true }
        case .noName, .absent: break
        }
    }

    /// The functions that take a member of a role or a login
    /// (https://learn.microsoft.com/en-us/sql/t-sql/functions/security-functions-transact-sql),
    /// the arguments that name the owner of a job, the account of its step and
    /// the one that is looked up
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/sp-add-job-transact-sql,
    /// https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/sp-add-jobstep-transact-sql,
    /// https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/xp-logininfo-transact-sql),
    /// EXECUTE AS as a clause and as a statement
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/execute-as-clause-transact-sql,
    /// https://learn.microsoft.com/en-us/sql/t-sql/statements/execute-as-transact-sql),
    /// SETUSER, and the owner
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/alter-authorization-transact-sql).
    private mutating func readTransactSQL(_ word: String, at index: Int) {
        let next = self.word(index + 1)
        switch word {
        case "EXEC", "EXECUTE":
            isCall = next != "AS"
            // CALLER, SELF and OWNER are no names, and USER and LOGIN are found
            // by the AS.
            guard next == "AS", self.word(index + 2) == nil || isQuoted(index + 2) || isHole(index + 2) else { return }
            take(at: index + 2)
        case "AS":
            guard next == "USER" || next == "LOGIN", isPunctuation(index + 2, "=") else { return }
            take(at: index + 3)
        case "SETUSER":
            if isQuoted(index + 1) { take(at: index + 1) }
        case "AUTHORIZATION":
            guard next == "ON" else {
                if !isLiteral || begins(with: "CREATE") { take(at: index + 1) }
                return
            }
            guard let to = firstWord(of: ["TO"], from: index + 2) else { return }
            if self.word(to + 1) != "SCHEMA" || self.word(to + 2) != "OWNER" { take(at: to + 1) }
        case "USER", "LOGIN", "ROLE":
            // `ON USER::x`
            if isPunctuation(index + 1, ":"), isPunctuation(index + 2, ":") {
                take(at: index + 3)
            } else if word == "LOGIN", ["FOR", "FROM"].contains(self.word(index - 1)) {
                // Elsewhere it is a table, since the word is not reserved.
                take(at: index + 1, if: principal != nil)
            } else if word == "LOGIN" {
                readChange(at: index)
            }
        case "NAME": readChange(at: index)
        case "MEMBER":
            // `ALTER TABLE t ADD member int` adds a column.
            if ["ADD", "DROP"].contains(self.word(index - 1)) { take(at: index + 1, if: principal != nil) }
        case "CREDENTIAL":
            isCredential = ["ALTER", "CREATE", "SCOPED"].contains(self.word(index - 1))
        case "IDENTITY":
            guard isPunctuation(index + 1, "="), let text = placeOfText(at: index + 2) else { return }
            if !Self.credentialKinds.contains(plain(text).uppercased()) { take(at: index + 2, if: isCredential) }
        case "@ACCTNAME", "@DATABASE_USER_NAME", "@OWNER_LOGIN_NAME":
            if isPunctuation(index + 1, "=") { take(at: index + 2, if: isCall) }
        case "XP_LOGININFO":
            if isCall, isQuoted(index + 1) || next?.hasPrefix("@") == true && !isPunctuation(index + 2, "=") { take(at: index + 1) }
        case "DATABASE_PRINCIPAL_ID", "IS_MEMBER", "IS_ROLEMEMBER", "IS_SRVROLEMEMBER", "LOGINPROPERTY", "SUSER_ID", "SUSER_SID", "USER_ID":
            // Behind a schema it is a function that somebody wrote.
            guard isPunctuation(index + 1, "("), !isPunctuation(index - 1, ".") else { return }
            // The second argument of LOGINPROPERTY is the property.
            for argument in items(in: index + 1).prefix(word == "LOGINPROPERTY" ? 1 : 2) where placeOfText(at: argument.lowerBound) != nil { take(at: argument.lowerBound) }
        default:
            if Self.accountProcedures.contains(word) { found.isUnclear = true }
        }
    }

    /// `ALTER USER a WITH NAME = b, LOGIN = c`. Many tables have such a column,
    /// so of a statement whose beginning is not known only a piece that begins
    /// with WITH is doubtful.
    private mutating func readChange(at index: Int) {
        guard isPunctuation(index + 1, "="), principal != nil || word(known) == "WITH" else { return }
        take(at: index + 2, if: principal != nil)
    }

    /// What IDENTITY says of a credential that has no account
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/create-credential-transact-sql,
    /// https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/sp-invoke-external-rest-endpoint-transact-sql).
    private static let credentialKinds: Set<String> = [
        "HTTPENDPOINTHEADERS", "HTTPENDPOINTQUERYSTRING", "MANAGED IDENTITY", "S3 ACCESS KEY", "SHARED ACCESS SIGNATURE",
    ]

    /// Security procedures that take an account as an argument
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/security-stored-procedures-transact-sql).
    private static let accountProcedures: Set<String> = [
        "SP_ADDAPPROLE", "SP_ADDLINKEDSRVLOGIN", "SP_ADDLOGIN", "SP_ADDROLE", "SP_ADDROLEMEMBER", "SP_ADDSRVROLEMEMBER", "SP_ADDUSER",
        "SP_APPROLEPASSWORD", "SP_CHANGEDBOWNER", "SP_CHANGEOBJECTOWNER", "SP_CHANGE_USERS_LOGIN", "SP_DEFAULTDB", "SP_DEFAULTLANGUAGE",
        "SP_DENYLOGIN", "SP_DROPAPPROLE", "SP_DROPLINKEDSRVLOGIN", "SP_DROPLOGIN", "SP_DROPROLE", "SP_DROPROLEMEMBER", "SP_DROPSRVROLEMEMBER",
        "SP_DROPUSER", "SP_GRANTDBACCESS", "SP_GRANTLOGIN", "SP_PASSWORD", "SP_REVOKEDBACCESS", "SP_REVOKELOGIN", "SP_SETAPPROLE",
    ]

    /// The definer
    /// (https://dev.mysql.com/doc/refman/8.4/en/stored-objects-security.html),
    /// the roles
    /// (https://dev.mysql.com/doc/refman/8.4/en/set-role.html,
    /// https://mariadb.com/kb/en/set-default-role/,
    /// https://mariadb.com/kb/en/create-role/),
    /// SHOW GRANTS (https://dev.mysql.com/doc/refman/8.4/en/show-grants.html),
    /// KILL USER (https://mariadb.com/kb/en/kill/) and the account of a replica
    /// (https://dev.mysql.com/doc/refman/8.4/en/start-replica.html,
    /// https://dev.mysql.com/doc/refman/8.4/en/change-replication-source-to.html).
    private mutating func readMySQL(_ word: String, at index: Int) {
        let next = self.word(index + 1), before = self.word(index - 1)
        switch word {
        case "DEFINER":
            guard isPunctuation(index + 1, "=") else { return }
            // Behind the kind of the object it is a column, see `readColumn`.
            let isHead = index == start || !isHole(start) && begins(with: "ALTER", "CREATE")
                && !tokens[start..<index].contains { $0.word.map({ Self.kinds.contains($0) }) == true }
            take(at: index + 2, if: isHead)
        case "SET":
            if next == "ROLE" {
                takeRoles(from: index + 2)
            } else if next == "PASSWORD", self.word(index + 2) == "FOR" {
                take(at: index + 3)
            }
        case "ROLE":
            // `GRANT … AS x WITH ROLE y`, and no message such as
            // `CONCAT(who, ' with role ', role)`.
            let endsGrant = before == "WITH" && (self.word(start) == "GRANT" || isHole(start) && !isUnknown(index + 1))
            guard before == "DEFAULT" || endsGrant else { return }
            // MySQL has TO in front of the accounts, and MariaDB FOR.
            if let end = takeRoles(from: index + 1), before == "DEFAULT", ["FOR", "TO"].contains(self.word(end)) { takeList(from: end + 1) }
        case "ADMIN":
            if before == "WITH", next != "OPTION" { take(at: index + 1, if: principal != nil) }
        case "AS":
            if self.word(start) == "GRANT" { take(at: index + 1) }
        case "GRANTS":
            guard before == "SHOW", next == "FOR", let end = take(at: index + 2) else { return }
            if self.word(end) == "USING" { takeList(from: end + 1) }
        case "CHANGE", "START":
            isReplication = next.map { ["GROUP_REPLICATION", "MASTER", "REPLICA", "REPLICATION", "SLAVE"].contains($0) } == true
        case "MASTER_USER", "PRIVILEGE_CHECKS_USER", "SOURCE_USER":
            if isPunctuation(index + 1, "=") { take(at: index + 2, if: isReplication) }
        case "USER":
            if isPunctuation(index + 1, "=") {
                // Elsewhere it is a column, which many tables have.
                if isReplication { take(at: index + 2) }
            } else if self.word(start) == "KILL", index - start <= 3 {
                // `KILL HARD QUERY USER x`
                take(at: index + 1)
            } else if self.word(start + 1) == "SERVER" || isHole(start) {
                readOption(at: index)
            }
        default:
            break
        }
    }

    /// The roles at `start`, or those behind ALL EXCEPT.
    @discardableResult
    private mutating func takeRoles(from start: Int) -> Int? {
        takeList(from: word(start) == "ALL" && word(start + 1) == "EXCEPT" ? start + 2 : start)
    }

    private static let kinds: Set<String> = ["EVENT", "FUNCTION", "PACKAGE", "PROCEDURE", "TRIGGER", "VIEW"]

    /// `OPTIONS (USER 'x')` of a server that tables are read from. In a query
    /// of MySQL `user 'x'` gives a column another name.
    private mutating func readOption(at index: Int) {
        guard index + 1 < tokens.count, tokens[index + 1].kind == .string, principal != index - 1 else { return }
        let isOfServer = word(start) == "ALTER" || word(start) == "CREATE"
        // The options of a server are few.
        guard isOfServer || tokens[max(start, index - 20)..<index].contains(where: { $0.word == "OPTIONS" }) else { return }
        take(at: index + 1, if: isOfServer)
    }

    /// (https://www.postgresql.org/docs/current/sql-set-role.html,
    /// https://www.postgresql.org/docs/current/sql-set-session-authorization.html,
    /// https://www.postgresql.org/docs/current/sql-reassign-owned.html,
    /// https://www.postgresql.org/docs/current/sql-createrole.html,
    /// https://www.postgresql.org/docs/current/sql-createpolicy.html,
    /// https://www.postgresql.org/docs/current/sql-alterdefaultprivileges.html,
    /// https://www.postgresql.org/docs/current/sql-altertable.html,
    /// https://www.postgresql.org/docs/current/functions-info.html)
    private mutating func readPostgres(_ word: String, at index: Int) {
        let next = self.word(index + 1), before = self.word(index - 1)
        switch word {
        case "SET": readSetting(at: index)
        case "SET_CONFIG": readSetConfig(at: index)
        case "REGROLE": readRoleType(at: index)
        case "TO_REGROLE":
            if isPunctuation(index + 1, "("), placeOfText(at: index + 2) != nil { take(at: index + 2, holdsIdentifier: true) }
        case "PG_HAS_ROLE":
            guard isPunctuation(index + 1, "(") else { return }
            // The last argument is a right, or a list of them.
            for argument in items(in: index + 1).dropLast() where placeOfText(at: argument.lowerBound) != nil { take(at: argument.lowerBound) }
        case "PG_GET_USERBYID":
            guard isPunctuation(index + 1, "("), let value = wholeValue(index..<behindGroup(index + 1)) else { return }
            takeTexts(at: texts(comparedWith: value))
        case "CURRENT_SETTING":
            guard isPunctuation(index + 1, "("), isText(index + 2), Self.accountSettings.contains(plain(index + 2).lowercased()),
                  let value = wholeValue(index..<behindGroup(index + 1)) else { return }
            takeTexts(at: texts(comparedWith: value))
        case "OWNER":
            if next == "TO" {
                if index == start || begins(with: "ALTER") { take(at: index + 2) }
            } else if self.word(start) == "CREATE", ["DATABASE", "TABLESPACE"].contains(self.word(start + 1)) {
                take(at: isPunctuation(index + 1, "=") ? index + 2 : index + 1)
            }
        case "OWNED":
            // `ALTER TABLE ALL IN TABLESPACE a OWNED BY x`. A sequence is owned by
            // a column.
            let isInTablespace = self.word(index - 2) == "TABLESPACE" && self.word(index - 3) == "IN" && self.word(index - 4) == "ALL"
            guard next == "BY", before == "REASSIGN" || before == "DROP" || isInTablespace, let end = takeList(from: index + 2) else { return }
            if self.word(end) == "TO" { take(at: end + 1) }
        case "AUTHORIZATION":
            if before != "SESSION", begins(with: "CREATE") { take(at: index + 1) }
        case "GRANTED":
            if next == "BY", !isHole(start) || !isUnknown(index + 2) { take(at: index + 2) }
        case "RENAME":
            // Behind a beginning that is not known it is a table more often.
            if next == "TO", principal != nil { take(at: index + 2) }
        case "FOR":
            if next == "ROLE" || next == "USER", self.word(start) == "ALTER", self.word(start + 1) == "DEFAULT" { takeList(from: index + 2) }
        case "ON":
            if next == "ROLE", ["COMMENT", "SECURITY"].contains(self.word(start)) { take(at: index + 2) }
        case "TO":
            if self.word(start + 1) == "POLICY", before != "RENAME" { takeList(from: index + 1) }
        case "ADMIN", "GROUP", "ROLE", "USER":
            if let principal, index > principal + 1 {
                takeList(from: index + 1)
            } else if word == "USER" {
                readOption(at: index)
            } else if before == "IN" {
                take(at: index + 1, if: false)
            }
        default:
            // Behind another schema it is a function that somebody wrote.
            guard Self.rightsFunctions.contains(word), isPunctuation(index + 1, "("),
                  !isPunctuation(index - 1, ".") || name(at: index - 2) == "PG_CATALOG" else { return }
            // Without an account they ask for the one of the session, and the
            // object comes first.
            let arguments = items(in: index + 1)
            guard arguments.count == (word == "HAS_COLUMN_PRIVILEGE" ? 4 : 3), let account = arguments.first?.lowerBound,
                  placeOfText(at: account) != nil else { return }
            take(at: account)
        }
    }

    private static let accountSettings: Set<String> = ["role", "session_authorization"]
    /// (https://www.postgresql.org/docs/current/functions-info.html#FUNCTIONS-INFO-ACCESS)
    private static let rightsFunctions: Set<String> = [
        "HAS_ANY_COLUMN_PRIVILEGE", "HAS_COLUMN_PRIVILEGE", "HAS_DATABASE_PRIVILEGE", "HAS_FOREIGN_DATA_WRAPPER_PRIVILEGE", "HAS_FUNCTION_PRIVILEGE",
        "HAS_LANGUAGE_PRIVILEGE", "HAS_LARGEOBJECT_PRIVILEGE", "HAS_PARAMETER_PRIVILEGE", "HAS_SCHEMA_PRIVILEGE", "HAS_SEQUENCE_PRIVILEGE",
        "HAS_SERVER_PRIVILEGE", "HAS_TABLE_PRIVILEGE", "HAS_TABLESPACE_PRIVILEGE", "HAS_TYPE_PRIVILEGE",
    ]

    /// `'x'::regrole`, `CAST('x' AS regrole)` and `regrole 'x'`
    /// (https://www.postgresql.org/docs/current/datatype-oid.html).
    private mutating func readRoleType(at index: Int) {
        let first = isPunctuation(index - 1, ".") ? index - 2 : index
        if isText(index + 1) {
            take(at: index + 1, holdsIdentifier: true)
        } else if isPunctuation(first - 1, ":"), isPunctuation(first - 2, ":"), isText(first - 3) {
            take(at: first - 3, holdsIdentifier: true)
        } else if word(first - 1) == "AS", isText(first - 2), word(first - 4) == "CAST" {
            take(at: first - 2, holdsIdentifier: true)
        }
    }

    /// `SET [LOCAL | SESSION] ROLE x`, `SET role TO x` or `= x`, and the same
    /// for `SESSION AUTHORIZATION`.
    private mutating func readSetting(at index: Int) {
        // `UPDATE t SET role = 'x'` can begin in a piece that is not known.
        var place = index + 1, isColumn = hasUpdate, isKnown = !isHole(start)
        if ["LOCAL", "SESSION"].contains(word(place)), ["ROLE", "SESSION", "SESSION_AUTHORIZATION"].contains(word(place + 1)) {
            place += 1
            isColumn = false
            isKnown = true
        }
        if word(place) == "SESSION", word(place + 1) == "AUTHORIZATION" {
            take(at: place + 2)
        } else if word(place) == "ROLE" || word(place) == "SESSION_AUTHORIZATION" {
            if isPunctuation(place + 1, "=") {
                if !isColumn { take(at: place + 2, if: isKnown) }
            } else {
                take(at: word(place + 1) == "TO" ? place + 2 : place + 1)
            }
        }
    }

    /// `set_config('role', 'x', true)`
    /// (https://www.postgresql.org/docs/current/functions-admin.html#FUNCTIONS-ADMIN-SET).
    private mutating func readSetConfig(at index: Int) {
        guard isPunctuation(index + 1, "("), index + 2 < tokens.count else { return }
        let comma = SQLSecretRedactor.passed(tokens, from: index + 3, closing: false)
        guard tokens[index + 2].kind == .string, isPunctuation(comma, ",") else {
            found.isUnclear = true
            return
        }
        isRead.insert(index + 2)
        guard Self.accountSettings.contains(plain(index + 2).lowercased()), !isPunctuation(comma + 1, "<") else { return }
        if isText(comma + 1) { take(at: comma + 1) } else { found.isUnclear = true }
    }

    // MARK: Rights

    /// (https://www.postgresql.org/docs/current/sql-grant.html,
    /// https://www.postgresql.org/docs/current/sql-revoke.html,
    /// https://learn.microsoft.com/en-us/sql/t-sql/statements/revoke-transact-sql,
    /// https://dev.mysql.com/doc/refman/8.4/en/grant.html)
    private mutating func readGrant(_ word: String, at index: Int) {
        guard self.word(index + 1) != "OPTION", word != "DENY" || driver == .sqlserver else { return }
        // PostgreSQL does not reserve REVOKE, so a column can have the name.
        guard driver != .postgres || index == start || begins(with: "ALTER") else { return }
        guard let to = firstWord(of: word == "REVOKE" ? ["TO", "FROM"] : ["TO"], from: index + 1) else { return }
        if driver == .postgres, word == "REVOKE", isHole(start) { return take(at: to + 1, if: false) }
        guard let end = takeList(from: to + 1, passesOptions: driver == .mysql) else { return }

        if driver == .sqlserver {
            var last = end
            if self.word(last) == "WITH", self.word(last + 1) == "GRANT" { last += 3 }
            if self.word(last) == "CASCADE" { last += 1 }
            if self.word(last) == "AS" { take(at: last + 1) }
            return
        }
        var place = index + 1
        if self.word(place) == "PROXY", self.word(place + 1) == "ON" {
            take(at: place + 2)
            return
        }
        // Without an object it is about roles.
        guard !tokens[place..<to].contains(where: { $0.word == "ON" }) else { return }
        if self.word(place + 1) == "OPTION", self.word(place + 2) == "FOR" { place += 3 }
        if self.word(place) == "IF", self.word(place + 1) == "EXISTS" { place += 2 }
        while place < to {
            // Two words are a right, such as ALL PRIVILEGES.
            if case .name(_, let end) = operand(at: place), end == to || isPunctuation(end, ",") { take(at: place) }
            guard let comma = tokens[place..<to].firstIndex(where: { $0.kind == .punctuation(",") }) else { return }
            place = comma + 1
        }
    }

    /// CREATE, ALTER, DROP or RENAME of a USER, a ROLE, a LOGIN or a GROUP.
    private mutating func readPrincipal(at index: Int) {
        // `ALTER ROLE a DROP MEMBER b` goes on.
        if driver == .sqlserver, word(index + 1) != "MEMBER" { forgetStatement() }
        // `ALTER TABLE t DROP role` drops a column.
        let isKnown = index == start || driver == .sqlserver || word(index) == "CREATE" && isHole(start)
            || driver == .mysql && word(start) != "ALTER" && !isHole(start)
        guard isKnown || isHole(start) else { return }
        var place = index + 1
        if word(place) == "OR", word(place + 1) == "REPLACE" { place += 2 }
        if driver == .sqlserver, word(place) == "APPLICATION" || word(place) == "SERVER" { place += 1 }
        switch word(place) {
        case "USER"?, "ROLE"?: break
        case "LOGIN"? where driver == .sqlserver: break
        case "GROUP"? where driver == .postgres: break
        default: return
        }
        place += 1
        let isMapping = word(place) == "MAPPING"
        if isMapping { place += 1 }
        if word(place) == "IF" { place += word(place + 1) == "NOT" ? 3 : 2 }
        if isMapping {
            if word(place) == "FOR" { take(at: place + 1) }
            return
        }
        guard isKnown else { return take(at: place, if: false) }
        principal = index
        guard word(index) == "RENAME" else {
            takeList(from: place, passesOptions: driver == .mysql)
            return
        }
        // `RENAME USER a TO b, c TO d`
        while let end = take(at: place), word(end) == "TO", let last = take(at: end + 1), isPunctuation(last, ",") { place = last + 1 }
    }

    // MARK: Who runs it

    /// Whether `word` gives the account of the session. Without parentheses only
    /// a reserved word does, since any other one can be a column
    /// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/reserved-keywords-transact-sql,
    /// https://www.postgresql.org/docs/current/sql-keywords-appendix.html,
    /// https://dev.mysql.com/doc/refman/8.4/en/keywords.html).
    private func givesSessionAccount(_ word: String, hasParentheses: Bool) -> Bool {
        switch (driver, word) {
        case (_, "CURRENT_USER"): true
        case (.sqlserver, "SESSION_USER"), (.sqlserver, "SYSTEM_USER"), (.sqlserver, "USER"): true
        case (.sqlserver, "ORIGINAL_LOGIN"), (.sqlserver, "SUSER_NAME"), (.sqlserver, "SUSER_SNAME"), (.sqlserver, "USER_NAME"): hasParentheses
        case (.postgres, "CURRENT_ROLE"), (.postgres, "SESSION_USER"), (.postgres, "USER"): true
        case (.mysql, "CURRENT_ROLE"), (.mysql, "SESSION_USER"), (.mysql, "SYSTEM_USER"), (.mysql, "USER"): hasParentheses
        default: false
        }
    }

    /// `CURRENT_USER = 'x'`, `'x' = CURRENT_USER`, `CURRENT_USER IN ('x', 'y')`
    /// and `CASE CURRENT_USER WHEN 'x'`.
    private mutating func readComparison(_ word: String, at index: Int) {
        let hasParentheses = isPunctuation(index + 1, "(")
        // Behind a `.` it is a column, whatever its name.
        guard givesSessionAccount(word, hasParentheses: hasParentheses), !isPunctuation(index - 1, ".") else { return }
        guard let value = wholeValue(index..<(hasParentheses ? behindGroup(index + 1) : index + 1)) else { return }
        takeTexts(at: texts(comparedWith: value))
    }

    /// The column of a catalog that holds accounts, compared with a text. Other
    /// tables can have a column of the same name, so the statement has to read
    /// the catalog, and on SQL Server and MySQL nothing else beside it.
    private mutating func readColumn(_ name: String, at index: Int) {
        let isAccount = switch driver {
        case .sqlserver: name == "NAME" || name == "LOGINNAME"
        case .mysql: ["DEFAULT_ROLE_USER", "DEFINER", "FROM_USER", "PROXIED_USER", "TO_USER", "USER"].contains(name)
        default: readsPostgresCatalog && (name == "ROLNAME" || name == "USENAME")
        }
        guard isAccount, let value = wholeValue(index..<index + 1) else { return }
        // `SET name = 'x'` and `SELECT name = 'x'` compare nothing.
        guard driver != .sqlserver || isOperator(value.lowerBound - 1) || canBeginCondition(value.lowerBound) else { return }
        let places = texts(comparedWith: value)
        guard !places.isEmpty, driver == .postgres || readsAccounts(before: index) else { return }
        takeTexts(at: places)
    }

    /// Whether the condition at `index` belongs to a query of one catalog that
    /// holds accounts, and of nothing else
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-catalog-views/security-catalog-views-transact-sql,
    /// https://dev.mysql.com/doc/refman/8.4/en/grant-tables.html,
    /// https://dev.mysql.com/doc/refman/8.4/en/information-schema.html).
    private func readsAccounts(before index: Int) -> Bool {
        var depth = tokens[index].depth, place = index - 1
        while place >= max(start, index - Self.longestCondition) {
            depth = min(depth, tokens[place].depth)
            if tokens[place].depth == depth, word(place) == "FROM" { break }
            place -= 1
        }
        guard word(place) == "FROM" else { return false }
        var parts: [String] = []
        place += 1
        while let part = name(at: place) {
            parts.append(part)
            place += 1
            guard isPunctuation(place, ".") else { break }
            place += 1
            // `master..syslogins`
            if isPunctuation(place, ".") {
                parts.append("DBO")
                place += 1
            }
        }
        if word(place) == "AS" { place += 1 }
        if word(place) != "WHERE", word(place) != "WITH", name(at: place) != nil { place += 1 }
        if word(place) == "WITH", isPunctuation(place + 1, "(") { place = behindGroup(place + 1) }
        guard word(place) == "WHERE", place < index, let table = parts.last else { return false }
        let schema = parts.dropLast().last
        if driver == .sqlserver {
            if ["SYSLOGINS", "SYSUSERS"].contains(table) { return schema == nil || schema == "DBO" || schema == "SYS" }
            return schema == "SYS" && ["DATABASE_PRINCIPALS", "SERVER_PRINCIPALS", "SQL_LOGINS"].contains(table)
        }
        return switch schema {
        case "MYSQL"?:
            [
                "COLUMNS_PRIV", "DB", "DEFAULT_ROLES", "GLOBAL_GRANTS", "PASSWORD_HISTORY", "PROCS_PRIV", "PROXIES_PRIV", "ROLE_EDGES",
                "TABLES_PRIV", "USER",
            ].contains(table)
        case "INFORMATION_SCHEMA"?: ["EVENTS", "PROCESSLIST", "ROUTINES", "TRIGGERS", "VIEWS"].contains(table)
        case "PERFORMANCE_SCHEMA"?: table == "PROCESSLIST"
        default: false
        }
    }

    /// How far a column can stand behind its FROM, in tokens.
    private static let longestCondition = 100

    /// The word or the quoted name at `index`, in upper case.
    private func name(at index: Int) -> String? {
        guard tokens.indices.contains(index) else { return nil }
        return tokens[index].kind == .quotedIdentifier ? plain(index).uppercased() : tokens[index].word
    }

    /// `value` with its qualifiers, its casts and the calls around it that leave
    /// an account what it is, as in `lower(current_user)::text`. Nil in another
    /// call: `region_of(current_user) = 'EU'` names no account.
    private func wholeValue(_ value: Range<Int>) -> Range<Int>? {
        var first = value.lowerBound, end = value.upperBound
        // A name has no more than four parts.
        for _ in 0..<3 where first > 1 && isPunctuation(first - 1, ".") { first -= 2 }
        for _ in 0..<SecretWords.mostParentheses {
            end = SQLSecretRedactor.passed(tokens, from: end, closing: false)
            guard isPunctuation(first - 1, "(") else { return first..<end }
            let function = name(at: first - 2)
            if isPunctuation(end, ")") {
                let isGroup = function.map { Self.conditions.contains($0) } ?? true
                guard isGroup || ["LOWER", "LTRIM", "RTRIM", "TRIM", "UPPER"].contains(function) else { return nil }
                first -= isGroup ? 1 : 2
                end += 1
            } else if function == "SUBSTRING_INDEX", isPunctuation(end, ","), isText(end + 1), plain(end + 1) == "@", isPunctuation(end + 2, ","),
                      end + 4 < tokens.count, tokens[end + 3].text(in: source) == "1", isPunctuation(end + 4, ")") {
                // Without the host.
                first -= 2
                end += 5
            } else {
                return first..<end
            }
        }
        return first..<end
    }

    /// Behind these a parenthesis opens no call.
    private static let conditions: Set<String> = [
        "AND", "CASE", "ELSE", "ELSEIF", "ELSIF", "HAVING", "IF", "NOT", "ON", "OR", "RETURN", "SELECT", "THEN", "UNTIL", "WHEN", "WHERE", "WHILE",
        "XOR",
    ]

    /// Where the texts stand that `value` is compared with.
    private func texts(comparedWith value: Range<Int>) -> [Int] {
        var places: [Int] = [], before = value.lowerBound - 1
        while value.lowerBound - before <= 3, isOperator(before) { before -= 1 }
        if before < value.lowerBound - 1, isLiteralText(before) {
            let text = isNational(before) ? before - 1 : before
            if driver != .sqlserver || canBeginCondition(text) || isJoined(before: text) { places.append(text) }
        }

        var place = value.upperBound
        if word(value.lowerBound - 1) == "CASE" { return places + textsOfCase(from: place) }
        if word(place) == "IS" {
            place += word(place + 1) == "NOT" ? 2 : 1
            guard word(place) == "DISTINCT", word(place + 1) == "FROM" else { return places }
            place += 2
        } else {
            if word(place) == "NOT" { place += 1 }
            if word(place) == "IN", isPunctuation(place + 1, "(") {
                return places + items(in: place + 1).filter { item in
                    guard let text = placeOfText(at: item.lowerBound), isLiteralText(text) else { return false }
                    let end = SQLSecretRedactor.passed(tokens, from: text + 1, closing: false)
                    return end == item.upperBound || SQLSecretRedactor.behindJoin(tokens, at: end) != nil
                }.map(\.lowerBound)
            }
            guard let behind = behindOperator(place) else { return places }
            place = behind
        }
        if let text = placeOfText(at: place), isLiteralText(text) { places.append(place) }
        return places
    }

    /// Whether a condition of SQL Server can begin at `index`, by the word in
    /// front of it. In a select list `'Login' = SUSER_SNAME()` names the column
    /// (https://learn.microsoft.com/en-us/sql/t-sql/queries/select-clause-transact-sql).
    private func canBeginCondition(_ index: Int) -> Bool {
        isPunctuation(index - 1, "(") || isHole(index - 1) || word(index - 1).map { Self.conditionStarts.contains($0) } == true
    }

    private static let conditionStarts: Set<String> = ["AND", "CASE", "HAVING", "IF", "NOT", "ON", "OR", "WHEN", "WHERE", "WHILE"]

    /// The texts behind each WHEN of the CASE whose value ends at `index`.
    private func textsOfCase(from index: Int) -> [Int] {
        var places: [Int] = [], inner = 0
        for place in index..<min(tokens.count, index + Self.longestStatement) {
            switch word(place) {
            case "CASE"?: inner += 1
            case "END"? where inner == 0: return places
            case "END"?: inner -= 1
            case "WHEN"? where inner == 0:
                var item = place + 1
                while let text = placeOfText(at: item), isLiteralText(text) {
                    places.append(item)
                    guard isPunctuation(text + 1, ",") else { break }
                    item = text + 2
                }
            default: continue
            }
        }
        return places
    }

    private mutating func takeTexts(at places: [Int]) {
        for place in places {
            // `'night' || '_batch' = current_user`. Behind something that is only
            // known when the routine runs, SQL Server can take the text for the
            // name of a column.
            let isUnclear = isJoined(before: place) || driver == .sqlserver && isHole(place - 1)
            if isUnclear { found.isUnclear = true } else { take(at: place) }
        }
    }

    private func isOperator(_ index: Int) -> Bool { ["=", "<", ">", "!"].contains { isPunctuation(index, $0) } }

    /// The index behind the comparison at `index`, also behind `~*` and the
    /// like of PostgreSQL
    /// (https://www.postgresql.org/docs/current/functions-matching.html).
    private func behindOperator(_ index: Int) -> Int? {
        if word(index) == "LIKE" || word(index) == "ILIKE" { return index + 1 }
        var end = index
        while end - index < 3 {
            let isPattern = driver == .postgres && (isPunctuation(end, "~") || end > index && isPunctuation(end, "*"))
            guard isPattern || isOperator(end) else { break }
            end += 1
        }
        return end > index ? end : nil
    }

    /// The parts between the commas of the parenthesis at `open`.
    private func items(in open: Int) -> [Range<Int>] {
        guard let group = groups[open] else { return [] }
        var items: [Range<Int>] = [], first = open + 1
        for comma in group.commas {
            items.append(first..<comma)
            first = comma + 1
        }
        let end = group.close ?? tokens.count
        if first < end { items.append(first..<end) }
        return items
    }

    // MARK: Names

    private enum Operand {
        /// The tokens of the name with its host, and the index behind them.
        case name(String, end: Int)
        /// A word such as DEFAULT or PUBLIC.
        case noName(end: Int)
        case absent
        /// It is put together elsewhere, or written in another form.
        case unclear
    }

    private static let noNames: Set<String> = [
        "ALL", "CURRENT_ROLE", "CURRENT_USER", "DEFAULT", "PUBLIC", "SESSION_USER", "SYSTEM_USER", "USER",
    ]
    /// No engine takes these for the name of an account without quotes.
    private static let reserved: Set<String> = [
        "AND", "AS", "BY", "FOR", "FROM", "IF", "IN", "IS", "NOT", "NULL", "ON", "OR", "SELECT", "SET", "THEN", "TO", "WHERE", "WITH",
    ]
    /// What can stand behind a name in the same statement. It need not be all:
    /// behind another word it is not certain where the name ends.
    private static let continuations: Set<String> = [
        "ACCOUNT", "ADD", "ADMIN", "AS", "ATTRIBUTE", "AUTHORIZATION", "BYPASSRLS", "CASCADE", "CONNECTION", "CREATEDB", "CREATEROLE", "DEFAULT",
        "DISCARD", "ENCRYPTED", "FAILED_LOGIN_ATTEMPTS", "FOR", "FROM", "GRANTED", "IDENTIFIED", "IGNORE", "IN", "INHERIT", "LOGIN", "MODIFY",
        "NOBYPASSRLS", "NOCREATEDB", "NOCREATEROLE", "NOINHERIT", "NOLOGIN", "NOREPLICATION", "NOSUPERUSER", "OWNER", "PASSWORD",
        "PASSWORD_LOCK_TIME", "REPLICATION", "REQUIRE", "RESET", "RESTRICT", "ROLE", "SUPERUSER", "SYSID", "TO", "USER", "USING", "VALID",
        "WITHOUT",
        // ALTER LOGIN, and what ends a block.
        "DISABLE", "ELSE", "ENABLE", "END",
    ]

    private func operand(at start: Int) -> Operand {
        guard start < tokens.count else {
            // `'SET ROLE '` waits for a name.
            let last = excerpt.bytes.last
            return isLiteral && (last == 0x20 || last == 0x0A || last == UInt8(ascii: "=")) ? .unclear : .absent
        }
        var place = start, isBare = false
        if let text = placeOfText(at: start) { place = text }
        switch tokens[place].kind {
        case .word:
            guard let word = tokens[place].word else { return .absent }
            if isHole(place) || word.hasPrefix("@") { return .unclear }
            // `U&'x'` and `_utf8mb4'x'` have rules of their own.
            if touches(place + 1), isPunctuation(place + 1, "&") || tokens[place + 1].kind == .string { return .unclear }
            if Self.noNames.contains(word) || word == "NONE" && driver != .sqlserver {
                return .noName(end: isPunctuation(place + 1, "(") ? behindGroup(place + 1) : place + 1)
            }
            if Self.reserved.contains(word) { return .absent }
            isBare = true
        case .quotedIdentifier, .string:
            let written = tokens[place].text(in: source)
            let hasEscape = written.contains("\\") && tokens[place].kind == .string && (rules.escapes || written.first?.uppercased() == "E")
            if hasEscape || isHole(place) { return .unclear }
            if plain(place).isEmpty { return .absent }
            // Every account of SQL Server is in this role.
            if driver == .sqlserver, plain(place).uppercased() == "PUBLIC" { return .noName(end: place + 1) }
            // On PostgreSQL they stand for no role and for every one
            // (https://www.postgresql.org/docs/current/sql-set-role.html,
            // https://www.postgresql.org/docs/current/functions-info.html#FUNCTIONS-INFO-ACCESS).
            if driver == .postgres, ["none", "public"].contains(plain(place)) { return .noName(end: place + 1) }
        case .dollarBody:
            return .unclear
        case .punctuation(let sign):
            if sign == ":" { return isPunctuation(place + 1, ":") || isPunctuation(place + 1, "=") ? .absent : .unclear }
            return "%{$?\\".unicodeScalars.contains(sign) ? .unclear : .absent
        case .number, .executableComment:
            return .absent
        }
        guard let end = behindHost(place + 1) else { return .unclear }
        if tokens[place].kind == .string, SQLSecretRedactor.behindJoin(tokens, at: end) != nil || joiningCommas.contains(end) { return .unclear }
        if isBare {
            // A column of a row, or a function.
            if isPunctuation(end, ".") || isPunctuation(end, "(") { return .absent }
            if touches(end), case .punctuation(let sign) = tokens[end].kind, "-%{$&#\\".unicodeScalars.contains(sign) { return .unclear }
        }
        return .name(plain(place), end: end)
    }

    /// What stands at `index`, for a place that names an account. In a text in
    /// quotes a name counts only when the text goes on as a statement behind it
    /// and when it is known how the statement begins.
    private func account(at index: Int) -> Operand {
        let what = operand(at: index)
        guard isLiteral, index < tokens.count else { return what }
        switch what {
        case .noName, .absent: return what
        case .name, .unclear: break
        }
        let isFollowed = goesOn(behind: what, at: index)
        // `Create user accounts failed`
        if isFollowed == false, !isCode { return .absent }
        if case .name = what, isFollowed == true, isCode, !isHole(0), !isHole(start) { return what }
        return .unclear
    }

    /// Whether the text goes on as a statement does behind `what` at `index`,
    /// nil when it ends there.
    private func goesOn(behind what: Operand, at index: Int) -> Bool? {
        if case .name(_, let end) = what { return goesOn(at: end) }
        // `%I`, `{0}`
        var end = (placeOfText(at: index) ?? index) + 1
        while touches(end), ![",", ";", ")"].contains(where: { isPunctuation(end, $0) }) { end += 1 }
        return goesOn(at: end)
    }

    /// The same for the token behind a name, at `index`: an option, a separator, a
    /// word that begins another statement, or what is joined to the text.
    private func goesOn(at index: Int) -> Bool? {
        guard index > 0, index < tokens.count else { return nil }
        if isUnknown(index) { return true }
        let isBehindQuotes = tokens[index - 1].kind == .string || tokens[index - 1].kind == .quotedIdentifier
        if let word = tokens[index].word {
            // SQL Server needs no `;`, and these words are reserved there.
            if driver == .sqlserver, Self.transactSQLStarts.contains(word) { return true }
            // `CREATE DEFINER = a@b SQL SECURITY INVOKER VIEW v`
            if driver == .mysql, word == "SQL" || Self.kinds.contains(word) { return true }
            // `current_user = 'x' ORDER BY a`
            if isBehindQuotes, Self.pieces.contains(word) || word == "COLLATE" { return true }
            return Self.reserved.contains(word) || Self.openings.contains(word) || Self.continuations.contains(word)
        }
        // `ALTER USER a 2 FACTOR UNREGISTER`
        if driver == .mysql, tokens[index].kind == .number { return word(index + 1) == "FACTOR" }
        // `'x' = current_user`, `'x'::name`
        if isBehindQuotes, isOperator(index) || isPunctuation(index, ":") { return true }
        return [",", ";", ")"].contains { isPunctuation(index, $0) }
    }

    /// The index behind the host of MySQL at `index`, if there is one. Nil when
    /// the host is not all there.
    private func behindHost(_ index: Int) -> Int? {
        guard driver == .mysql, index < tokens.count else { return index }
        var end = index
        if isPunctuation(index, "@") {
            guard index + 1 < tokens.count, !isHole(index + 1) else { return nil }
            switch tokens[index + 1].kind {
            case .string, .quotedIdentifier: return index + 2
            case .word, .number: end = index + 2
            default: return nil
            }
        } else if let word = tokens[index].word, word.hasPrefix("@"), !word.hasPrefix("@@") {
            guard !isHole(index) else { return nil }
            end = index + 1
        } else {
            return index
        }
        // `10.0.0.1` and `db1.example` are several tokens.
        while touches(end) {
            switch tokens[end].kind {
            case .word, .number, .punctuation("."): end += 1
            default: return end
            }
        }
        return end
    }

    /// Takes out the account at `start`. Nil when none stands there.
    /// - Parameter holdsIdentifier: Whether a text is read as a name is, with
    ///   double quotes in it.
    @discardableResult
    private mutating func take(at start: Int, holdsIdentifier: Bool = false) -> Int? {
        switch account(at: start) {
        case .name(let written, let end):
            let name = holdsIdentifier && written.hasPrefix("\"") ? SQLStatementClassifier.unquoted(written) : written
            let first = bytes(of: tokens[start].range).lowerBound, last = bytes(of: tokens[end - 1].range).upperBound
            let range = excerpt.inWhole(first..<last)
            isRead.formUnion(start..<end)
            found.ranges.append(range)
            found.names.append(name)
            return end
        case .noName(let end): return end
        case .absent: return nil
        case .unclear:
            found.isUnclear = true
            return nil
        }
    }

    /// Takes out the account at `index` where the statement is known to be one
    /// that names an account there. The same words can mean something else in
    /// another statement, so where the beginning is only known when the routine
    /// runs, an account there is not certain.
    private mutating func take(at index: Int, if isKnown: Bool) {
        if isKnown {
            take(at: index)
        } else if isHole(start) {
            switch account(at: index) {
            case .name, .unclear: found.isUnclear = true
            case .noName, .absent: break
            }
        }
    }

    /// Takes out the accounts of the list at `start`. Gives the index behind
    /// it, and nil when no list stands there.
    /// - Parameter passesOptions: Whether an account can have options behind it,
    ///   such as `IDENTIFIED BY`.
    @discardableResult
    private mutating func takeList(from start: Int, passesOptions: Bool = false) -> Int? {
        var place = start, behind: Int?
        while true {
            if driver == .postgres, word(place) == "GROUP" { place += 1 }
            guard let end = take(at: place) else { return behind }
            place = end
            if passesOptions {
                let depth = tokens[start].depth
                while place < tokens.count, !isPunctuation(place, ",") || tokens[place].depth != depth { place += 1 }
            }
            behind = place
            guard isPunctuation(place, ",") else { return behind }
            place += 1
        }
    }

    // MARK: Texts in quotes

    private mutating func readBody(at index: Int, language: String?) {
        var body = Excerpt()
        body.append(contents(of: index), of: excerpt, quote: quote(of: index), escapes: escapes(index))
        if let language = language?.uppercased(), language != "SQL", language != "PLPGSQL" {
            // Another language has other quotes and comments.
            found.passages.append(Passage(excerpt: body, range: body.bytes.indices, isOtherLanguage: true))
            if SQLSecretRedactor.mentions(Self.statementWords, in: body.text) { found.isUnclear = true }
            return
        }
        found.add(Self.accounts(in: body, by: rules, isLiteral: false, nesting: nesting + 1))
    }

    private static let statementWords: [StaticString] = [
        "set role", "set local role", "set session role", "session authorization", "config(", "owner to", "owned by", "grant ", "revoke ",
        "create role", "create user", "alter role", "alter user", "drop role", "drop user",
    ]

    /// Reads the text at `index` with all that is joined to it. What is only
    /// known when the routine runs is a hole in it.
    private mutating func readText(at index: Int) {
        guard !isRead.contains(index) else { return }
        var joined = Excerpt(), place = isNational(index) ? index - 1 : index
        let isShown = isMessage(at: place)
        if isJoined(before: place) { joined.appendHole(isAlone: true) }
        while place < tokens.count {
            let end: Int
            if let text = placeOfText(at: place) {
                joined.append(contents(of: text), of: excerpt, quote: quote(of: text), escapes: escapes(text))
                isRead.insert(text)
                end = text + 1
            } else {
                joined.appendHole()
                guard let behind = behindValue(place) else { break }
                end = behind
            }
            let next = SQLSecretRedactor.passed(tokens, from: end, closing: false)
            if let behind = SQLSecretRedactor.behindJoin(tokens, at: next) {
                place = behind
            } else if joiningCommas.contains(next) {
                place = next + 1
            } else if driver != .sqlserver, next == end, placeOfText(at: end) != nil {
                // `'a' 'b'` is one text.
                place = end
            } else {
                break
            }
        }
        // What is joined to a message belongs to it.
        if !isShown { found.add(Self.accounts(in: joined, by: rules, isLiteral: true, nesting: nesting + 1)) }
    }

    /// Whether the text at `index` is only shown
    /// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/print-transact-sql,
    /// https://learn.microsoft.com/en-us/sql/t-sql/language-elements/raiserror-transact-sql,
    /// https://www.postgresql.org/docs/current/plpgsql-errors-and-messages.html,
    /// https://dev.mysql.com/doc/refman/8.4/en/signal.html).
    private func isMessage(at index: Int) -> Bool {
        let before = word(index - 1), first = word(index - 2)
        if before == "PRINT" || before == "RAISE" { return true }
        if first == "RAISE", let before { return Self.messageLevels.contains(before) }
        return isPunctuation(index - 1, "(") && (first == "RAISERROR" || first == "PRINT") || isPunctuation(index - 1, "=") && first == "MESSAGE_TEXT"
    }

    private static let messageLevels: Set<String> = ["DEBUG", "EXCEPTION", "INFO", "LOG", "NOTICE", "WARNING"]

    /// Whether something is joined to the front of the text at `index`.
    private func isJoined(before index: Int) -> Bool {
        if isPunctuation(index - 1, "+") || joiningCommas.contains(index - 1) { return true }
        // `@sql += 'x'`
        if isPunctuation(index - 1, "="), isPunctuation(index - 2, "+") { return true }
        return isPunctuation(index - 1, "|") && isPunctuation(index - 2, "|")
    }

    /// The index behind the variable, call or group at `index`, nil for
    /// anything else.
    private func behindValue(_ index: Int) -> Int? {
        var place = index
        while place - index < 3, ["-", "@", ":", "$"].contains(where: { isPunctuation(place, $0) }) { place += 1 }
        guard place < tokens.count else { return nil }
        switch tokens[place].kind {
        case .punctuation("("): return behindGroup(place)
        case .word where tokens[place].word == "CASE": return nil
        case .word, .quotedIdentifier, .number: place += 1
        default: return nil
        }
        while isPunctuation(place, "."), place + 1 < tokens.count { place += 2 }
        return isPunctuation(place, "(") ? behindGroup(place) : place
    }

    /// What stands between the quotes of the text at `index`, in bytes.
    private func contents(of index: Int) -> Range<Int> {
        let range = bytes(of: tokens[index].range)
        if case .dollarBody(let tag) = tokens[index].kind {
            let length = tag.utf8.count + 2, first = min(range.lowerBound + length, range.upperBound)
            // One that never closes has no second tag.
            return first..<max(first, range.upperBound - length)
        }
        guard let mark = quote(of: index), let open = excerpt.bytes[range].firstIndex(of: mark) else { return range }
        let last = range.upperBound - 1
        return open + 1..<(last > open && excerpt.bytes[last] == mark ? last : range.upperBound)
    }

    private func quote(of index: Int) -> UInt8? {
        if case .dollarBody = tokens[index].kind { return nil }
        return excerpt.bytes[bytes(of: tokens[index].range)].first { $0 == 0x27 || $0 == 0x22 }
    }

    /// `E'…'` of PostgreSQL escapes with a backslash, and so does every literal
    /// of MySQL.
    private func escapes(_ index: Int) -> Bool {
        guard tokens[index].kind == .string else { return false }
        return rules.escapes || excerpt.bytes[bytes(of: tokens[index].range).lowerBound] | 0x20 == UInt8(ascii: "e")
    }

    // MARK: Tokens

    private func word(_ index: Int) -> String? { tokens.indices.contains(index) ? tokens[index].word : nil }

    private func isPunctuation(_ index: Int, _ sign: Unicode.Scalar) -> Bool {
        tokens.indices.contains(index) && tokens[index].kind == .punctuation(sign)
    }

    private func touches(_ index: Int) -> Bool {
        index > 0 && index < tokens.count && tokens[index - 1].range.upperBound == tokens[index].range.lowerBound
    }

    private func isHole(_ index: Int) -> Bool {
        tokens.indices.contains(index) && tokens[index].text(in: source).unicodeScalars.contains(Excerpt.hole)
    }

    /// Whether nothing is known of the word, the name or the text at `index`.
    private func isUnknown(_ index: Int) -> Bool {
        let place = placeOfText(at: index) ?? index
        guard tokens.indices.contains(place) else { return false }
        let scalars = plain(place).unicodeScalars
        return !scalars.isEmpty && scalars.allSatisfy { $0 == Excerpt.hole }
    }

    /// Whether `N` of SQL Server stands in front of the text at `index`.
    private func isNational(_ index: Int) -> Bool { word(index - 1) == "N" && touches(index) }

    /// Without quotes, and without the host that a text of MySQL can hold.
    private func plain(_ index: Int) -> String {
        let name = SQLStatementClassifier.unquoted(tokens[index].text(in: source))
        guard driver == .mysql, tokens[index].kind == .string, let sign = name.lastIndex(of: "@"), sign > name.startIndex else { return name }
        return String(name[..<sign])
    }

    /// Whether the token is a text. SQL Server takes one in double quotes for a
    /// text by a setting
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-quoted-identifier-transact-sql).
    private func isText(_ index: Int) -> Bool {
        guard tokens.indices.contains(index) else { return false }
        switch tokens[index].kind {
        case .string, .dollarBody: return true
        case .quotedIdentifier: return driver == .sqlserver && source.unicodeScalars[tokens[index].range.lowerBound] == "\""
        default: return false
        }
    }

    /// The place of the text at `index`, which is one further behind an `N`.
    private func placeOfText(at index: Int) -> Int? {
        if isText(index) { return index }
        return isText(index + 1) && isNational(index + 1) ? index + 1 : nil
    }

    /// Whether the text at `index` is one by every setting. In double quotes it
    /// can be a column of SQL Server.
    private func isLiteralText(_ index: Int) -> Bool { isText(index) && tokens[index].kind != .quotedIdentifier }

    private func isQuoted(_ index: Int) -> Bool {
        placeOfText(at: index) != nil || tokens.indices.contains(index) && tokens[index].kind == .quotedIdentifier
    }

    /// The first of `words` from `index` on, outside of parentheses.
    private mutating func firstWord(of words: [String], from index: Int) -> Int? {
        guard index < tokens.count else { return nil }
        let depth = tokens[index - 1].depth, end = min(tokens.count, index + Self.longestStatement)
        for place in index..<end where tokens[place].depth == depth {
            if let word = tokens[place].word, words.contains(word) { return place }
        }
        // Each GRANT of a long text would else read all of it.
        if end < tokens.count { found.isUnclear = true }
        return nil
    }

    private static let longestStatement = 2_000

    /// The index behind the parenthesis that closes the one at `open`.
    private func behindGroup(_ open: Int) -> Int { groups[open]?.close.map { $0 + 1 } ?? tokens.count }

    private func bytes(of range: Range<String.Index>) -> Range<Int> { Self.bytes(of: range, in: source) }

    private static func bytes(of range: Range<String.Index>, in source: String) -> Range<Int> {
        let utf8 = source.utf8
        return utf8.distance(from: utf8.startIndex, to: range.lowerBound)..<utf8.distance(from: utf8.startIndex, to: range.upperBound)
    }
}

/// A part of a text where a name that was found can stand once more: a comment,
/// or the body of a routine that is not written in SQL.
private struct Passage {
    let excerpt: Excerpt
    let range: Range<Int>
    var isOtherLanguage = false
}

/// Finds names as whole words, in one pass however many they are. Letters of
/// ASCII are the same in both cases.
private struct NameSearch {
    /// In lower case.
    private var names: Set<ArraySlice<UInt8>> = []
    /// Of the names, the longest first: `CORP\jane` goes before `jane`.
    private let lengths: [Int]
    /// Whether a name begins with a byte.
    private var isFirst = [Bool](repeating: false, count: 256)

    /// They tell nothing about a server, and most have another meaning too: the
    /// root of a tree, a public holiday.
    private static let ofEveryServer: Set<String> = [
        "ADMINISTRATORS", "BULKADMIN", "DBCREATOR", "DBO", "DB_ACCESSADMIN", "DB_BACKUPOPERATOR", "DB_DATAREADER", "DB_DATAWRITER", "DB_DDLADMIN",
        "DB_OWNER", "DB_SECURITYADMIN", "DISKADMIN", "GUEST", "INFORMATION_SCHEMA", "LOCAL SERVICE", "MYSQL", "NETWORK SERVICE", "POSTGRES",
        "PROCESSADMIN", "PUBLIC", "ROOT", "SA", "SECURITYADMIN", "SERVERADMIN", "SETUPADMIN", "SYS", "SYSADMIN", "SYSTEM", "USERS",
    ]
    /// No engine has a longer name, so a longer text is a pattern.
    private static let longest = 512

    init(_ found: [String]) {
        for name in found {
            let short = name.lastIndex(of: "\\").map { String(name[name.index(after: $0)...]) }
            for form in [name, short].compactMap(\.self) where form.count > 1 && form.utf8.count <= Self.longest {
                guard !Self.ofEveryServer.contains(form.uppercased()) else { continue }
                let bytes = form.utf8.map(Self.lower)
                names.insert(bytes[...])
                isFirst[Int(bytes[0])] = true
            }
        }
        lengths = Set(names.map(\.count)).sorted(by: >)
    }

    /// In the bytes of the whole text.
    func places(in passage: Passage) -> [Range<Int>] {
        let bytes = passage.excerpt.bytes, last = passage.range.upperBound
        var places: [Range<Int>] = [], index = passage.range.lowerBound
        while index < last {
            guard isFirst[Int(Self.lower(bytes[index]))], Self.isEdge(index, of: bytes) else {
                index += 1
                continue
            }
            let first = index
            let matched = lengths.first { length in
                guard first + length <= last, Self.isEdge(first + length, of: bytes) else { return false }
                return names.contains(bytes[first..<first + length].map(Self.lower)[...])
            }
            guard let matched else {
                index += 1
                continue
            }
            places.append(passage.excerpt.inWhole(first..<first + matched))
            index += matched
        }
        return places
    }

    private static func lower(_ byte: UInt8) -> UInt8 { UInt8(ascii: "A")...UInt8(ascii: "Z") ~= byte ? byte | 0x20 : byte }

    /// Whether a word ends or begins in front of the byte at `index`.
    private static func isEdge(_ index: Int, of bytes: [UInt8]) -> Bool {
        !continuesWord(before: index, of: bytes) || !continuesWord(at: index, of: bytes)
    }

    private static func continuesWord(before index: Int, of bytes: [UInt8]) -> Bool {
        var first = index - 1
        // The first byte of a scalar that has several.
        while first > 0, index - first < 4, bytes[first] & 0xC0 == 0x80 { first -= 1 }
        return first >= 0 && continuesWord(at: first, of: bytes)
    }

    private static func continuesWord(at index: Int, of bytes: [UInt8]) -> Bool {
        guard index < bytes.count else { return false }
        let scalars = String(decoding: bytes[index..<min(index + (bytes[index] < 0x80 ? 1 : 4), bytes.count)], as: UTF8.self).unicodeScalars
        return scalars.first.map(SQLSecretRedactor.continuesWord) == true
    }
}

/// A text that is put together from parts of another one, and where each of its
/// bytes stands there.
private struct Excerpt {
    /// Stands for what is not known. It is a letter, so that it becomes a part
    /// of the name beside it.
    static let hole: Unicode.Scalar = "\u{A000}"

    private(set) var bytes: [UInt8] = []
    private var starts: [Int] = []
    private var ends: [Int] = []

    init() {}

    init(_ text: String) {
        bytes = Array(text.utf8)
        starts = Array(bytes.indices)
        ends = bytes.indices.map { $0 + 1 }
    }

    var text: String { String(decoding: bytes, as: UTF8.self) }

    /// - Parameters:
    ///   - quote: What stands around the part, and twice in it for once.
    ///   - escapes: Whether a backslash escapes what follows it.
    mutating func append(_ range: Range<Int>, of other: Excerpt, quote: UInt8?, escapes: Bool) {
        var index = range.lowerBound
        while index < range.upperBound {
            let byte = other.bytes[index], next = index + 1 < range.upperBound ? other.bytes[index + 1] : nil
            var last = index
            if let next, byte == quote, next == quote {
                last += 1
                bytes.append(byte)
            } else if let next, escapes, byte == UInt8(ascii: "\\") {
                last += 1
                bytes.append(next == UInt8(ascii: "n") || next == UInt8(ascii: "r") ? 0x0A : next)
            } else {
                bytes.append(byte)
            }
            starts.append(other.starts[index])
            ends.append(other.ends[last])
            index = last + 1
        }
    }

    /// - Parameter isAlone: Whether a word behind it is one of its own.
    mutating func appendHole(isAlone: Bool = false) {
        let place = ends.last ?? 0, written = Array(String(Self.hole).utf8) + (isAlone ? [0x20] : [])
        bytes += written
        starts += repeatElement(place, count: written.count)
        ends += repeatElement(place, count: written.count)
    }

    /// Whether a comment in `range` is one that the server reads, such as
    /// `/*+ BKA(orders) */`
    /// (https://dev.mysql.com/doc/refman/8.4/en/optimizer-hints.html).
    func holdsHint(in range: Range<Int>) -> Bool {
        let opener = Array("/*+".utf8)
        return range.dropLast(2).contains { bytes[$0] == opener[0] && bytes[$0 + 1] == opener[1] && bytes[$0 + 2] == opener[2] }
    }

    /// `range` of this text in the whole one, which `init(_:)` was given.
    func inWhole(_ range: Range<Int>) -> Range<Int> { starts[range.lowerBound]..<ends[range.upperBound - 1] }
}
