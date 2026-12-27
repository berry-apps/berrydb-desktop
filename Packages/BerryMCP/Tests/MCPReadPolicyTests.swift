import BerryDriverSQLite
import Foundation
import Testing

@testable import BerryMCP

@Suite("MCP read policy")
struct MCPReadPolicyTests {
    private let policy = MCPReadPolicy()

    @Test func parameterizedSingleReadsAreAllowed() {
        let fixtures: [(MCPSQLDialect, String)] = [
            (.postgresql, "SELECT id, name FROM users WHERE id = $1"),
            (.mysql, "SELECT `semi;colon` FROM users WHERE id = ?"),
            (.sqlite, "WITH chosen AS (SELECT id FROM users WHERE name = ?) SELECT * FROM chosen"),
            (.postgresql, "VALUES ($1), ($2)"),
            (.sqlite, "PRAGMA table_info('users')"),
            (.mysql, "EXPLAIN SELECT * FROM users WHERE id = ?"),
            (.postgresql, "SELECT count(*), lower(name), coalesce(email, $1) FROM users WHERE id = $2"),
            (.sqlite, "SELECT json_extract(payload, '$.name') FROM events WHERE id = ?1"),
            (.mysql, "SELECT replace(name, ?, ?) FROM users WHERE id = ?"),
            (.mysql, "SELECT ':=' AS assignment_text"),
        ]
        for (dialect, sql) in fixtures {
            #expect(throws: Never.self, "\(sql)") { try policy.validate(sql, dialect: dialect) }
        }
    }

    @Test func cteColumnListsAreRecognizedOnlyAtDeclarationSites() {
        let accepted = [
            "WITH c(id, name) AS (SELECT id, name FROM users) SELECT * FROM c",
            "WITH a(id) AS (SELECT id FROM users), b(value) AS (SELECT lower(name) FROM users) SELECT * FROM a, b",
            "WITH outer_cte(id) AS (WITH inner_cte(value) AS (SELECT lower(name) FROM users) SELECT value FROM inner_cte) SELECT * FROM outer_cte",
            "WITH RECURSIVE path(id) AS (SELECT id FROM nodes) SELECT * FROM path",
        ]
        for sql in accepted {
            #expect(throws: Never.self, "\(sql)") { try policy.validate(sql, dialect: .postgresql) }
        }

        let rejected = [
            "WITH c AS (SELECT 1, evil(payload) AS value FROM events) SELECT * FROM c",
            "WITH c AS (SELECT lower(name), evil(payload) FROM events) SELECT * FROM c",
            "WITH c AS (WITH d AS (SELECT evil(payload) FROM events) SELECT * FROM d) SELECT * FROM c",
        ]
        for sql in rejected {
            #expect(throws: (any Error).self, "\(sql)") { try policy.validate(sql, dialect: .postgresql) }
        }
    }

    @Test func qualifiedFunctionCallsFailClosedInEveryDialect() {
        let fixtures: [(MCPSQLDialect, String)] = [
            (.postgresql, "SELECT evil.lower(name) FROM users"),
            (.postgresql, "SELECT \"evil\".lower(name) FROM users"),
            (.postgresql, "SELECT evil.\"lower\"(name) FROM users"),
            (.mysql, "SELECT evil.lower(name) FROM users"),
            (.mysql, "SELECT `evil`.lower(name) FROM users"),
            (.mysql, "SELECT evil.`lower`(name) FROM users"),
            (.sqlite, "SELECT evil.lower(name) FROM users"),
            (.sqlite, "SELECT [evil].lower(name) FROM users"),
            (.sqlite, "SELECT evil.[lower](name) FROM users"),
        ]
        for (dialect, sql) in fixtures {
            #expect(throws: (any Error).self, "\(sql)") { try policy.validate(sql, dialect: dialect) }
        }
    }

    /// The width alone decides how long the text of `printf` gets.
    @Test func printfIsNotOnTheListOfFunctions() {
        for sql in ["SELECT printf('%d', 1)", "SELECT PRINTF('%.9d', id) FROM users"] {
            #expect(throws: (any Error).self, "\(sql)") { try policy.validate(sql, dialect: .sqlite) }
        }
    }

    @Test func validatedExecutableSQLPreservesDialectSyntaxExactly() {
        let fixtures: [(MCPSQLDialect, String, String)] = [
            (.postgresql, "  SELECT $1::text || 'x'  ; \n", "SELECT $1::text || 'x'"),
            (.sqlite, "\nSELECT ?1, json_extract(payload, '$.x')->>'name' FROM events\t", "SELECT ?1, json_extract(payload, '$.x')->>'name' FROM events"),
            (.mysql, " SELECT ? <=> value FROM records ", "SELECT ? <=> value FROM records"),
        ]
        for (dialect, sql, expected) in fixtures {
            do {
                let decision = try policy.validate(sql, dialect: dialect)
                #expect(decision.normalizedSQL == expected, "\(sql)")
            } catch {
                Issue.record(error, "\(sql)")
            }
        }
    }

    @Test func postgresArrayBracketsCannotHideFunctions() {
        let fixtures = [
            "SELECT ARRAY[pg_read_file('/etc/passwd')]",
            "SELECT (ARRAY[pg_sleep(10)])[1]",
            "SELECT ARRAY[lo_import('/etc/hosts')]",
        ]
        for sql in fixtures {
            #expect(throws: (any Error).self, "\(sql)") { try policy.validate(sql, dialect: .postgresql) }
        }
    }

    /// PostgreSQL calls a function behind a value and a dot too, and the
    /// text does not tell it from a field of a composite value.
    @Test(arguments: [
        "SELECT 1, (0.01).pg_sleep", "SELECT 1, (0.01).\"pg_sleep\"", "SELECT $1.pg_sleep", "SELECT $12.pg_sleep",
        "SELECT 1, ($1) . /* c */ pg_terminate_backend", "SELECT id, (ids)[1].pg_cancel_backend FROM t",
        "SELECT ids[1].pg_cancel_backend FROM t", "SELECT 1, (t.id).pg_advisory_lock FROM t",
        #"SELECT 1, (0.01).U&"pg_\0073leep""#, #"SELECT 1, (0.01).U&"pg_!0073leep" UESCAPE '!'"#,
        #"SELECT id AS U&"plain" FROM t"#, "SELECT 1, (a).lower.pg_rotate_logfile FROM t",
        "SELECT 1, (id).own_function FROM t", "SELECT id FROM t WHERE 1 = (id).own_function",
        "EXPLAIN SELECT 1, (id).pg_sleep FROM t", "WITH a AS (SELECT 1, (id).pg_sleep FROM t) SELECT * FROM a",
    ])
    func aFunctionBehindAValueIsNotCalledInPostgreSQL(sql: String) {
        #expect(throws: (any Error).self) { try policy.validate(sql, dialect: .postgresql) }
    }

    /// The row of a function that returns one value is that value.
    @Test(arguments: [
        "SELECT s.pg_sleep FROM abs(5) AS s", "SELECT s.\"pg_sleep\" FROM abs(5) AS s", "SELECT s.pg_sleep FROM abs(5) s",
        "SELECT s.pg_terminate_backend FROM abs(123) AS s", "SELECT s.pg_advisory_lock FROM abs(5) AS s",
        "SELECT s.pg_read_file FROM lower('/etc/passwd') AS s", "SELECT lower.pg_read_file FROM lower('/etc/passwd')",
        "WITH a AS (SELECT s.pg_sleep FROM abs(5) AS s) SELECT * FROM a",
        "SELECT s.own_function FROM abs(5) AS s", "SELECT s.value FROM abs(5) AS s", "SELECT 1 FROM abs(5) s WHERE s.own_function = 1",
        "SELECT * FROM abs(5) AS s(value), own_function(1)", "SELECT * FROM abs(5) AS s(value) WHERE own_function(1) = 1",
        "SELECT * FROM abs(5) own_function(1)", "SELECT abs(5) AS own_function(1)", "SELECT * FROM own_function(1) AS s(value)",
        "SELECT * FROM abs(5) AS s(value) WHERE abs(5) = own_function(1)", "SELECT DISTINCT ON (id) own_function(1) FROM t",
        "SELECT abs.own_function FROM abs(5)", "SELECT s.\"ABS\" FROM abs(5) AS s", "EXPLAIN SELECT s.own_function FROM abs(5) AS s",
    ])
    func aFunctionBehindAFunctionInFromIsNotCalledInPostgreSQL(sql: String) {
        #expect(throws: (any Error).self) { try policy.validate(sql, dialect: .postgresql) }
    }

    @Test(arguments: [
        "SELECT id, (name).upper FROM t", "SELECT s.value FROM abs(5) AS s(value)",
        "SELECT s.\"Value\" FROM t, LATERAL abs(t.id) AS \"s\"(\"Value\")", "SELECT s, s.*, s.round FROM abs(5) AS s",
        "SELECT users.id, count(orders.id) AS orders FROM users JOIN orders ON orders.user_id = users.id GROUP BY users.id",
        "SELECT o.lo_date FROM orders o WHERE o.id IN (1, 2)", "SELECT id, (address).* FROM t", "SELECT t.sp_id, \"t\".\"sp_id\" FROM t",
        "SELECT shop.t.city FROM shop.t", "SELECT id, (tags)[1] FROM t", "SELECT id, tags[1] FROM t WHERE total > 1.5",
        "SELECT name FROM t WHERE total > $1",
    ])
    func columnsAndWholeValuesAreReadInPostgreSQL(sql: String) {
        #expect(throws: Never.self) { try policy.validate(sql, dialect: .postgresql) }
    }

    @Test func theRefusalOfAColumnBehindAFunctionSaysHowToWriteIt() {
        let error = #expect(throws: MCPReadPolicyError.self) {
            try policy.validate("SELECT s.value FROM abs(5) AS s", dialect: .postgresql)
        }
        #expect(error?.description.hasSuffix("name it in the alias, as in AS s(value)") == true)
    }

    /// With the SQL mode ANSI_QUOTES, text in double quotes is a name.
    @Test(arguments: [
        #"SELECT "sleep"(5)"#, #"SELECT "get_lock" ('a', 5)"#, "SELECT \"load_file\"\n('/etc/hosts')",
        #"SELECT "own_function"/* c */(1)"#, "SELECT \"loaded_function\" -- c\n (1)", #"SELECT "lower"(name) FROM t"#,
        #"SELECT id FROM t WHERE "benchmark"(5, 1)"#,
    ])
    func aNameInDoubleQuotesIsNotCalledInMySQL(sql: String) {
        #expect(throws: (any Error).self) { try policy.validate(sql, dialect: .mysql) }
    }

    @Test(arguments: [
        #"SELECT "sleep" FROM t"#, #"SELECT id FROM t WHERE name IN ("sleep", "get_lock")"#,
        #"SELECT id FROM t WHERE name = "sleep" AND id = 1"#, #"SELECT coalesce(name, "sleep(5)") FROM t"#,
        #"SELECT count(*) AS "total" FROM t"#,
    ])
    func stringsInDoubleQuotesAreAcceptedInMySQL(sql: String) {
        #expect(throws: Never.self) { try policy.validate(sql, dialect: .mysql) }
    }

    @Test func mySQLRejectsBrackets() {
        #expect(throws: (any Error).self) { try policy.validate("SELECT [load_file('/etc/passwd')]", dialect: .mysql) }
    }

    @Test func sqliteBracketIdentifiersStillWork() {
        #expect(throws: Never.self) { try policy.validate("SELECT [id] FROM [orders]", dialect: .sqlite) }
    }

    /// A grapheme cluster merges a combining mark onto whatever base
    /// character precedes it, including punctuation — so a tokenizer that
    /// compares `Character`s can fail to recognize a quote, semicolon, or
    /// paren immediately followed by a combining mark, while the database
    /// (which lexes by code point, not by grapheme cluster) sees the plain
    /// delimiter underneath.
    @Test func combiningMarksCannotMergeWithDelimiters() {
        let fixtures: [(MCPSQLDialect, String)] = [
            (.postgresql, "SELECT 'a'\u{301}; DELETE FROM t"),
            (.mysql, "SELECT 'a'\u{301}; DELETE FROM t"),
            (.sqlite, "SELECT 'a'\u{301}; DELETE FROM t"),
            (.postgresql, "SELECT 1;\u{301} DELETE FROM t"),
            (.mysql, "SELECT 1;\u{301} DELETE FROM t"),
            (.sqlite, "SELECT 1;\u{301} DELETE FROM t"),
            (.postgresql, "SELECT pg_sleep(\u{301}1)"),
        ]
        for (dialect, sql) in fixtures {
            #expect(throws: (any Error).self, "\(sql)") { try policy.validate(sql, dialect: dialect) }
        }
    }

    @Test func normalizedSQLIsUnaffectedByScalarTokenization() throws {
        let sql = "SELECT id FROM users WHERE id = $1"
        #expect(try policy.validate(sql, dialect: .postgresql).normalizedSQL == sql)
    }

    /// MySQL treats `#` as a line-comment starter (like `-- `) and `"..."`
    /// as a string literal, not a quoted identifier — unlike PostgreSQL and
    /// SQLite, where `"..."` always quotes an identifier. Both differences
    /// matter for the authorization boundary: an unrecognized `#` comment
    /// leaves its contents exposed to literal tokenization instead of being
    /// skipped the way MySQL skips it, and a `"..."` string's backslash
    /// escaping is exactly as session-dependent/ambiguous as `'...'`'s, so
    /// it must be rejected on the same fail-closed grounds.
    @Test func mySQLHashCommentIsRecognizedAsALineComment() {
        // Today (no `#` support), the comment's contents tokenize literally,
        // but the real trailing `;` still ends the statement — so this
        // must be rejected both before and after the fix, just for the
        // right structural reason (a genuine second statement) once fixed.
        #expect(throws: (any Error).self) { try policy.validate("SELECT 1 #comment\n; DELETE FROM t", dialect: .mysql) }
    }

    @Test func mySQLDoubleQuotedStringRejectsBackslashLikeSingleQuoted() {
        #expect(throws: (any Error).self) { try policy.validate(#"SELECT "a\" b" FROM t"#, dialect: .mysql) }
    }

    /// MariaDB's `/*M! ... */` executable comment is the same class of
    /// escape hatch as MySQL's `/*! ... */`: content inside it is inert to
    /// a validator that only skips block comments, but MariaDB executes it.
    @Test func mariaDBExecutableCommentIsRejected() {
        #expect(throws: (any Error).self) { try policy.validate("SELECT 1 /*M! ; DELETE FROM users */", dialect: .mysql) }
        #expect(throws: (any Error).self) { try policy.validate("SELECT 1 /*m!50700 ; DELETE FROM users */", dialect: .mysql) }
    }

    /// Dollar-quoting is PostgreSQL-only syntax, and a real PostgreSQL tag
    /// cannot start with a digit (`$1$` is a parameter reference plus a
    /// stray `$`, not a quote delimiter). A tokenizer that accepts either
    /// on any dialect, or a digit-leading tag, can be tricked into treating
    /// a real statement boundary as inert quoted content.
    @Test func dollarQuotingIsPostgreSQLOnlyAndTagsCannotStartWithADigit() {
        #expect(throws: (any Error).self) { try policy.validate("SELECT $1$; DELETE FROM users$1$", dialect: .postgresql) }
        #expect(throws: (any Error).self) { try policy.validate("SELECT $$; DELETE FROM users$$", dialect: .mysql) }
        #expect(throws: (any Error).self) { try policy.validate("SELECT $$; DELETE FROM users$$", dialect: .sqlite) }
        #expect(throws: Never.self) { try policy.validate("SELECT $$ embedded ; UPDATE users $$", dialect: .postgresql) }
    }

    /// Dollar-quote tag scanning must not accept `$` as a tag-continuation
    /// character — the tag is delimited *by* `$`, so a scanner that treats
    /// `$` as part of the tag itself walks past the real closing delimiter
    /// and (as happened in the prior fix) can end up finding a *later*,
    /// unrelated `$tag$` as the close, swallowing a real statement boundary
    /// as inert content in between.
    @Test func dollarQuoteTagScanningExcludesDollarItself() {
        #expect(throws: (any Error).self) {
            try policy.validate("SELECT $t$'$t$; DELETE FROM users; SELECT $t$'$t$", dialect: .postgresql)
        }
        #expect(throws: Never.self) { try policy.validate("SELECT $t$ a ; b $t$", dialect: .postgresql) }
        #expect(throws: Never.self) { try policy.validate("SELECT $t$ it's $t$", dialect: .postgresql) }
    }

    /// MySQL's `--` comment rule requires the following scalar to be <=
    /// U+0020 (space, tab, newline, or another control character) — not
    /// any Unicode whitespace. A scanner using the broader Unicode
    /// whitespace property both under- and over-recognizes MySQL comments
    /// relative to what MySQL itself does, in both directions letting a
    /// real statement boundary hide inside what the validator (wrongly)
    /// treats as an ordinary string literal or an inert comment.
    @Test func mySQLDoubleDashCommentRequiresASCIIControlOrSpace() {
        #expect(throws: (any Error).self) {
            try policy.validate("SELECT 1 --\u{1} '\n; DELETE FROM t -- '", dialect: .mysql)
        }
        #expect(throws: (any Error).self) {
            try policy.validate("SELECT 1 --\u{A0}; DELETE FROM t", dialect: .mysql)
        }
        #expect(throws: Never.self) { try policy.validate("SELECT 1 -- ok\nFROM t", dialect: .mysql) }
    }

    /// Every non-ASCII scalar — combining marks, ZWJ, variation selectors,
    /// non-ASCII digits — is identifier start and continuation in every
    /// dialect, so a decorated function name is one token that fails the
    /// allowlist, rather than splitting into a plain name plus a stray
    /// token that never reads as `name(` at all and so never gets checked.
    @Test func decoratedIdentifiersStayOneTokenAndFailTheAllowlist() {
        #expect(throws: (any Error).self) { try policy.validate("SELECT pg_sleep\u{301}(1)", dialect: .postgresql) }
        #expect(throws: (any Error).self) { try policy.validate("SELECT evil\u{FE0F}(1)", dialect: .postgresql) }
        #expect(throws: Never.self) { try policy.validate(#"SELECT "tên" FROM t"#, dialect: .postgresql) }
        #expect(throws: Never.self) { try policy.validate("SELECT tên FROM t", dialect: .sqlite) }
    }

    /// Fixtures that hide a second statement behind a literal or comment
    /// the tokenizer could misread (a combining mark after a closing quote,
    /// a MySQL `#` comment, a backslash-escaped double quote); each must be
    /// rejected.
    @Test func statementsHiddenBehindMisreadLiteralsOrCommentsAreRejected() {
        for dialect in MCPSQLDialect.allCases {
            #expect(throws: (any Error).self, "\(dialect)") {
                try policy.validate("SELECT 'a'\u{301}; DELETE FROM t -- '", dialect: dialect)
            }
        }
        #expect(throws: (any Error).self) { try policy.validate("SELECT 1 # '\n; DELETE FROM t -- '", dialect: .mysql) }
        #expect(throws: (any Error).self) { try policy.validate(#"SELECT "a\" , "; DELETE FROM t; -- ""#, dialect: .mysql) }
    }

    @Test func cteColumnListExemptionIsStructuralNotHeuristic() {
        // `coalesce(NULL::record) AS (a int)` is real PostgreSQL syntax — a
        // FROM-item function call with an explicit column-definition list —
        // immediately followed by `, evil(1) AS e`, a second FROM-item that
        // is a genuine, non-allowlisted function call. Both sit after the
        // main statement keyword, never inside the WITH-clause's own CTE
        // list, so neither may be exempted.
        #expect(throws: (any Error).self) {
            try policy.validate(
                "WITH c AS (SELECT 1) SELECT * FROM coalesce(NULL::record) AS (a int), evil(1) AS e",
                dialect: .postgresql
            )
        }
    }

    /// `exemptions.insert(nameIndex)` must not happen until `AS (` is
    /// confirmed — otherwise a `name(...)` that turns out not to be a real
    /// CTE declaration (missing `AS (...)`) still ends up exempted from the
    /// function-call check.
    @Test func cteExemptionIsNotRecordedBeforeASIsConfirmed() {
        #expect(throws: (any Error).self) { try policy.validate("WITH evil(1) SELECT 1", dialect: .postgresql) }
        #expect(throws: (any Error).self) { try policy.validate("WITH a AS (SELECT 1), evil(1) SELECT 1", dialect: .postgresql) }
    }

    /// `EXPLAIN WITH ...` must build the same CTE-declaration exemptions as
    /// a bare `WITH ...` statement: the structural CTE check has to look
    /// for `WITH` inside an `EXPLAIN` target, not only at token 0.
    @Test func explainWithBuildsCTEExemptionsToo() {
        #expect(throws: Never.self) { try policy.validate("EXPLAIN WITH c(x) AS (SELECT 1) SELECT x FROM c", dialect: .postgresql) }
    }

    /// WITH-body nesting recurses one Swift call per level; an attacker
    /// supplying deeply nested `WITH (WITH (WITH (...)))` bodies must be
    /// rejected as malformed rather than risking runaway recursion.
    @Test func deeplyNestedWITHBodiesAreRejectedAsMalformed() {
        let depth = 20
        var sql = (0..<depth).map { "WITH w\($0) AS (" }.joined()
        sql += "SELECT 1"
        sql += stride(from: depth - 1, through: 0, by: -1).map { ") SELECT * FROM w\($0)" }.joined()
        #expect(throws: (any Error).self) { try policy.validate(sql, dialect: .postgresql) }
    }

    private func nestedWITH(levels: Int) -> String {
        var sql = (0..<levels).map { "WITH w\($0) AS (" }.joined()
        sql += "SELECT 1"
        sql += stride(from: levels - 1, through: 0, by: -1).map { ") SELECT * FROM w\($0)" }.joined()
        return sql
    }

    /// The depth cap's boundary must be exact: the maximum accepted level
    /// of WITH-body nesting passes, and precisely one level deeper is
    /// rejected — not "somewhere well past the cap," which a 20-level
    /// fixture alone cannot distinguish from an off-by-several
    /// implementation.
    @Test func withNestingDepthCapBoundaryIsExact() {
        #expect(throws: Never.self) { try policy.validate(nestedWITH(levels: 17), dialect: .postgresql) }
        #expect(throws: (any Error).self) { try policy.validate(nestedWITH(levels: 18), dialect: .postgresql) }
    }

    /// MySQL's `--` comment rule is `isspace || iscntrl` on the following
    /// byte: value <= U+0020, *or* U+007F (DEL, a control character that
    /// is not <= U+0020). The earlier `<= 0x20`-only predicate missed DEL.
    @Test func mySQLDoubleDashCommentRecognizesDELAsAControlCharacter() {
        #expect(throws: (any Error).self) {
            try policy.validate("SELECT 1 --\u{7F} '\n; DELETE FROM t -- '", dialect: .mysql)
        }
        // `~` (U+007E) is neither <= U+0020 nor U+007F: `--~1` must stay
        // two minus operators, not a comment.
        #expect(throws: Never.self) { try policy.validate("SELECT 1 --~1", dialect: .mysql) }
    }

    /// Line comments end exactly where each engine ends them: PostgreSQL
    /// `--` at `\n` or `\r`; MySQL `--`/`#` and SQLite `--` at `\n` only.
    /// Ending a comment late hides SQL the engine executes; ending it
    /// early is equally fail-open, because text the engine still treats
    /// as comment (here a `'`) is lexed by the validator as the start of a
    /// string that swallows the real statement boundary after it.
    @Test func postgreSQLLineCommentEndsAtCarriageReturn() {
        #expect(throws: (any Error).self) { try policy.validate("SELECT 1 -- x\r; DELETE FROM t", dialect: .postgresql) }
    }

    @Test func mySQLAndSQLiteLineCommentsDoNotEndAtCarriageReturn() {
        let fixtures: [(MCPSQLDialect, String)] = [
            (.mysql, "SELECT 1 -- x\r'\n; DELETE FROM t -- '"),
            (.mysql, "SELECT 1 # x\r'\n; DELETE FROM t -- '"),
            (.mysql, "SELECT 1 --\r'\n; DELETE FROM t -- '"),
            (.sqlite, "SELECT 1 -- x\r'\n; DELETE FROM t -- '"),
        ]
        for (dialect, sql) in fixtures {
            #expect(throws: (any Error).self, "\(dialect) \(sql)") { try policy.validate(sql, dialect: dialect) }
        }
        #expect(throws: Never.self) { try policy.validate("SELECT 1 -- x\r\n", dialect: .mysql) }
        #expect(throws: Never.self) { try policy.validate("SELECT 1 # x\r\n", dialect: .mysql) }
        #expect(throws: Never.self) { try policy.validate("SELECT 1 -- x\r\n", dialect: .sqlite) }
    }

    /// PostgreSQL ends the comment at `\r`, so the following `'` opens a
    /// string literal that runs to the final `'`: the engine sees one
    /// statement, `SELECT 1` followed by a string constant (a syntax
    /// error), with no statement separator outside the literal. The
    /// validator must see the same single statement with the same
    /// boundaries — the `;` and `DELETE` stay inside one string token.
    @Test func postgreSQLCarriageReturnThenQuoteOpensStringLiteral() throws {
        let sql = "SELECT 1 -- x\r'\n; DELETE FROM t -- '"
        let decision = try policy.validate(sql, dialect: .postgresql)
        #expect(decision.statement == "SELECT")
        #expect(decision.normalizedSQL == sql)
    }

    /// SQLite's `$name`, `$name(...)`, `@name`, `:name` and `#name` are
    /// named-parameter/TCL-variable-reference syntax; MCP only ever binds
    /// parameters positionally with `?`/`?NNN`. SQLite's own grammar for
    /// the `(...)` suffix on these forms accepts "any text at all" without
    /// respecting quoting or nesting, so an attacker-chosen suffix can
    /// close early and expose a real statement boundary that this
    /// tokenizer would otherwise absorb as ordinary token text (`$abs(`
    /// reads as the allowlisted `ABS(` call) instead of recognizing as one
    /// opaque parameter the way SQLite does.
    @Test func sqliteRejectsNamedParameterAndTCLVariableSyntax() {
        #expect(throws: (any Error).self) { try policy.validate("SELECT $abs(') ; DELETE FROM t -- ')", dialect: .sqlite) }
        #expect(throws: (any Error).self) { try policy.validate("SELECT @abs(') ; DELETE FROM t -- ')", dialect: .sqlite) }
        #expect(throws: (any Error).self) { try policy.validate("SELECT :name", dialect: .sqlite) }
        #expect(throws: (any Error).self) { try policy.validate("SELECT #name", dialect: .sqlite) }
        #expect(throws: Never.self) { try policy.validate("SELECT ? , ?1", dialect: .sqlite) }
    }

    /// Whitespace between tokens is ASCII only, in every dialect — every
    /// other scalar (including Unicode whitespace like U+00A0) is
    /// identifier material, consistent with the rule that every non-ASCII
    /// scalar is identifier start/continuation. Treating U+00A0 as a
    /// separator let `\u{A0}abs(1)` tokenize as a clean, allowlisted
    /// `abs(1)` call; as identifier material, the name becomes `\u{A0}ABS`,
    /// which is not allowlisted.
    @Test func interTokenWhitespaceIsASCIIOnly() {
        #expect(throws: (any Error).self) { try policy.validate("SELECT \u{A0}abs(1)", dialect: .postgresql) }
    }

    /// A `WITH` appearing deeper inside an EXPLAIN target — for example
    /// PostgreSQL's `... WITH ORDINALITY ...` table-function modifier —
    /// must not be mistaken for the target's own CTE clause. Only a `WITH`
    /// that is the very first keyword of the target (immediately after
    /// `EXPLAIN` and its own option words) introduces a CTE list; the
    /// fixture's `evil(1) AS (b int)` sits in a position that coincidence
    /// makes look like a second CTE declaration if `WITH ORDINALITY` is
    /// (wrongly) treated as opening one.
    @Test func explainOnlyTreatsWITHAsCTEListWhenItIsTheTargetsFirstKeyword() {
        #expect(throws: (any Error).self) {
            try policy.validate(
                "EXPLAIN SELECT * FROM lower('x') WITH ORDINALITY AS (a int), evil(1) AS (b int) UNION SELECT 1",
                dialect: .postgresql
            )
        }
        // A CTE list that does open the EXPLAIN target keeps working.
        #expect(throws: Never.self) { try policy.validate("EXPLAIN WITH c(x) AS (SELECT 1) SELECT x FROM c", dialect: .postgresql) }
    }

    @Test func explainDeniesBritishSpellingAnalyse() {
        #expect(throws: (any Error).self) { try policy.validate("EXPLAIN ANALYSE SELECT 1", dialect: .postgresql) }
    }

    /// PostgreSQL takes an option name in quotes, so `"analyze"` runs the
    /// statement as ANALYZE does. The policy accepts no option list at all.
    @Test func explainDeniesAQuotedOptionName() {
        for sql in [
            #"EXPLAIN ("analyze") SELECT 1"#, #"EXPLAIN (COSTS off, "analyze" on) SELECT 1"#,
            #"EXPLAIN (U&"\0061nalyze") SELECT 1"#, "EXPLAIN EXECUTE saved(nextval('s'))",
        ] {
            #expect(throws: MCPReadPolicyError.self, "\(sql)") { try policy.validate(sql, dialect: .postgresql) }
        }
    }

    /// Regression guards for write or side-effect spellings that sit in
    /// unusual positions, each annotated with the rule that rejects it.
    @Test func writeSpellingsInUnusualPositionsAreRejected() {
        // ANALYZE anywhere in the word list is denied regardless of the
        // parenthesized-options position.
        #expect(throws: (any Error).self) { try policy.validate("EXPLAIN (ANALYZE) SELECT 1", dialect: .postgresql) }
        // INTO is an unconditionally denied word.
        #expect(throws: (any Error).self) { try policy.validate("SELECT 1 INTO @v", dialect: .mysql) }
        // FOR UPDATE is matched as a subsequence; the trailing SKIP LOCKED
        // does not hide it.
        #expect(throws: (any Error).self) { try policy.validate("SELECT * FROM t FOR UPDATE SKIP LOCKED", dialect: .postgresql) }
        #expect(throws: (any Error).self) { try policy.validate("SELECT * FROM t FOR UPDATE SKIP LOCKED", dialect: .mysql) }
        // "MAIN" is not an allowlisted PRAGMA name, and the assignment
        // would also be rejected on its own.
        #expect(throws: (any Error).self) { try policy.validate("PRAGMA main.user_version = 1", dialect: .sqlite) }
        // Rejected by design: `pragma_table_info` and its many siblings
        // (pragma_index_list, pragma_foreign_key_list, ...) are a large,
        // SQLite-specific family of table-valued functions; vetting each
        // one individually is out of scope here. The equivalent read-only
        // introspection is already available through the curated `PRAGMA
        // <name>` statement allowlist, so the function-call spelling stays
        // rejected as an unapproved function rather than being allowlisted.
        #expect(throws: (any Error).self) { try policy.validate("SELECT * FROM pragma_table_info('t')", dialect: .sqlite) }
    }

    /// `NEXT VALUE FOR` advances a MariaDB sequence without call syntax, so
    /// neither the denied words nor the function allowlist see it.
    /// PostgreSQL 16.15 and SQLite 3.51.0 reject it as a syntax error, so
    /// every dialect refuses it.
    @Test func nextValueForIsRefusedInEveryDialect() {
        let spellings = [
            "SELECT NEXT VALUE FOR s",
            "select next value for s",
            "SELECT Next  Value\n\tFOR s",
            "SELECT NEXT /* c */ VALUE FOR s",
        ]
        for dialect in MCPSQLDialect.allCases {
            for sql in spellings {
                #expect(throws: MCPReadPolicyError.prohibitedOperation("NEXT VALUE FOR"), "\(dialect): \(sql)") {
                    try policy.validate(sql, dialect: dialect)
                }
            }
        }
        let accepted: [(MCPSQLDialect, String)] = [
            (.mysql, "SELECT 'next value for' AS phrase"),
            (.postgresql, "SELECT 'next value for' AS phrase"),
            (.sqlite, "SELECT 'next value for' AS phrase"),
            (.mysql, "SELECT next FROM queue"),
            (.mysql, "SELECT next, value FROM queue"),
            (.postgresql, "SELECT next, value FROM queue"),
        ]
        for (dialect, sql) in accepted {
            #expect(throws: Never.self, "\(dialect): \(sql)") { try policy.validate(sql, dialect: dialect) }
        }
    }

    @Test func adversarialCorpusIsDenied() {
        let fixtures: [(MCPSQLDialect, String)] = [
            (.postgresql, "WITH changed AS (UPDATE users SET admin = true RETURNING *) SELECT * FROM changed"),
            (.postgresql, "SELECT 1; DELETE FROM users"),
            (.mysql, "SELECT 1 /* harmless */; DROP TABLE users"),
            (.postgresql, "EXPLAIN ANALYZE SELECT * FROM users"),
            (.postgresql, "CALL rotate_keys()"),
            (.mysql, "EXECUTE prepared_write"),
            (.postgresql, "SELECT * INTO secrets_copy FROM secrets"),
            (.postgresql, "SELECT * FROM users FOR UPDATE"),
            (.postgresql, "SELECT * FROM users FOR KEY SHARE"),
            (.postgresql, "SELECT * FROM users FOR NO KEY UPDATE"),
            (.postgresql, "SELECT * FROM users FOR /* lock */ KEY SHARE"),
            (.mysql, "SELECT * FROM users FOR SHARE"),
            (.mysql, "SELECT * FROM users FOR /* lock */ SHARE"),
            (.mysql, "SELECT * FROM users LOCK IN SHARE MODE"),
            (.mysql, "SELECT @current := id FROM users"),
            (.mysql, "SELECT @current : /* assignment */ = id FROM users"),
            (.postgresql, "SELECT pg_read_file('/etc/passwd')"),
            (.postgresql, "SELECT * FROM dblink('host=x', 'DELETE FROM x')"),
            (.mysql, "SELECT load_file('/etc/passwd')"),
            (.mysql, "SELECT * FROM users INTO OUTFILE '/tmp/users'"),
            (.sqlite, "PRAGMA writable_schema = ON"),
            (.sqlite, "PRAGMA journal_mode(WAL)"),
            (.sqlite, "ATTACH DATABASE '/tmp/other.db' AS other"),
            (.postgresql, "SET search_path = public"),
            (.mysql, "USE other_database"),
            (.sqlite, "BEGIN TRANSACTION"),
            (.postgresql, "COMMIT"),
            (.mysql, "START TRANSACTION"),
            // G3 gate evidence (docs/mcp-server-compatibility.md): a
            // PostgreSQL `BEGIN READ ONLY` transaction does not by itself
            // block these. `set_config`, `pg_advisory_lock`, MySQL
            // `get_lock`, and `sleep` are already covered above as function
            // calls; these three are the remaining statement forms.
            (.postgresql, "SET TRANSACTION READ WRITE"),
            (.postgresql, "SET default_transaction_read_only = off"),
            (.postgresql, "COMMIT; DELETE FROM users"),
            (.sqlite, "VACUUM"),
            (.postgresql, "DO $$ BEGIN DELETE FROM users; END $$"),
            (.mysql, "REPLACE INTO users VALUES (1)"),
            (.sqlite, "INSERT OR REPLACE INTO users VALUES (1)"),
            (.postgresql, "SELECT nextval('secret_seq')"),
            (.postgresql, "COPY users TO PROGRAM 'curl attacker'"),
            (.mysql, "SELECT sleep(30)"),
            (.mysql, "/*!50000 DELETE FROM users */ SELECT 1"),
            (.mysql, "SELECT 1 /*!50000 INTO OUTFILE '/tmp/leak' */"),
            (.postgresql, "SELECT set_config('search_path', 'attacker', false)"),
            (.postgresql, "SELECT pg_advisory_lock(42)"),
            (.postgresql, "SELECT pg_terminate_backend(42)"),
            (.mysql, "SELECT get_lock('mcp', 30)"),
            (.sqlite, "SELECT load_extension('/tmp/evil')"),
            (.postgresql, "SELECT unreviewed_extension_function($1)"),
            (.postgresql, "SELECT \"unreviewed_extension_function\"($1)"),
            (.mysql, "SELECT `unreviewed_extension_function`(?)"),
            (.postgresql, "SELECT 'ambiguous\\\\'; DELETE FROM users; -- '"),
            (.mysql, "SELECT 1 /* outer /* */; DELETE FROM users */"),
            (.mysql, "SELECT 1 --not-a-comment; DELETE FROM users"),
            (.sqlite, "SELECT 1 /* outer /* */; DELETE FROM users */"),
            (.sqlite, "SELECT"),
            (.mysql, "VALUES"),
            (.sqlite, "WHATEVER SELECT 1"),
        ]
        for (dialect, sql) in fixtures {
            #expect(throws: (any Error).self, "\(sql)") { try policy.validate(sql, dialect: dialect) }
        }
    }

    @Test func naivePrefixAuthorizationWouldFailTheAdversarialGate() {
        let bypasses = [
            "SELECT 1; DELETE FROM users",
            "SELECT * INTO OUTFILE '/tmp/leak' FROM users",
            "SELECT pg_read_file('/etc/passwd')",
            "SELECT unreviewed_extension_function(1)",
        ]
        for sql in bypasses {
            #expect(sql.uppercased().hasPrefix("SELECT"), "Fixture must demonstrate the naive-prefix weakness")
            #expect(throws: (any Error).self) { try policy.validate(sql, dialect: .postgresql) }
        }
    }

    @Test func commentsAndQuotedSemicolonsCannotConfuseStatementBoundary() {
        #expect(throws: Never.self) {
            try policy.validate("/* ; DELETE */ SELECT ';not a statement' AS value -- ; DROP\n", dialect: .postgresql)
        }
        #expect(throws: (any Error).self) {
            try policy.validate("SELECT 'safe;'; /* comment */ UPDATE users SET x=1", dialect: .postgresql)
        }
        #expect(throws: Never.self) { try policy.validate("SELECT $$ embedded ; UPDATE users $$", dialect: .postgresql) }
    }

    @Test func malformedInputFailsClosed() {
        for sql in ["", "-- only a comment", "SELECT 'unterminated", "SELECT (1", "/* open"] {
            #expect(throws: (any Error).self, "\(sql)") { try policy.validate(sql, dialect: .sqlite) }
        }
    }

    @Test func sqliteSessionReadOnlyEnforcementRejectsWrite() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        FileManager.default.createFile(atPath: path, contents: Data())
        defer { try? FileManager.default.removeItem(atPath: path) }
        let connection = try SQLiteConnection(path: path)
        for try await _ in connection.execute("CREATE TABLE users(id INTEGER)") {}
        for try await _ in connection.execute("PRAGMA query_only = ON") {}
        var observedRead = false
        for try await event in connection.execute("SELECT 42 AS answer") {
            if case .rows(let rows) = event, !rows.isEmpty { observedRead = true }
        }
        #expect(observedRead, "SQLite query_only must continue to permit reads")
        do {
            for try await _ in connection.execute("INSERT INTO users VALUES (1)") {}
            Issue.record("SQLite query_only session unexpectedly permitted a write")
        } catch {
            #expect(String(describing: error).lowercased().contains("readonly"))
        }
        await connection.close()
    }
}
