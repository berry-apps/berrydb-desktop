import BerryDriverKit
import Foundation
import Testing

@testable import BerryCore

/// The formatted text, or the text itself when the formatter left it alone.
func formatted(_ sql: String, driver: DriverID? = nil, style: SQLFormatter.Style = .init()) -> String {
    guard case .formatted(let text, _) = SQLFormatter.format(sql, driver: driver, style: style) else { return sql }
    return text
}

/// A text one engine reads, with the parts a formatter must hand back as
/// they were written.
struct FormatterSample: CustomTestStringConvertible, Sendable {
    let name: String
    let driver: DriverID?
    let sql: String
    let kept: [String]

    init(_ name: String, _ driver: DriverID?, _ sql: String, kept: [String]) {
        self.name = name
        self.driver = driver
        self.sql = sql
        self.kept = kept
    }

    var testDescription: String { "\(name) (\(driver?.rawValue ?? "no engine"))" }

    static let all: [FormatterSample] = [
        .init("line comment in a condition", .postgres, "delete from t where a = 1 -- note\nand b = 2", kept: ["-- note\n"]),
        .init("line comment in a condition", .mysql, "delete from t where a = 1 -- note\nand b = 2", kept: ["-- note\n"]),
        .init("line comment in a condition", .sqlserver, "delete from t where a = 1 -- note\r\nand b = 2", kept: ["-- note\n"]),
        .init("line comment in a condition", .sqlite, "delete from t where a = 1 -- note\nand b = 2", kept: ["-- note\n"]),
        .init("line comment in a condition", nil, "delete from t where a = 1 -- note\nand b = 2", kept: ["-- note\n"]),
        .init("comment on a line of its own", .postgres, "select a\n-- why\n, b from t", kept: ["\n-- why\n"]),
        .init("empty line comment", .mysql, "select 1 --\n+ 2", kept: ["--\n"]),
        .init("hash comment", .mysql, "delete from t where a = 1 # it's a note\nand b = 2", kept: ["# it's a note\n"]),
        .init("two minus signs", .mysql, "select 5--1 from t", kept: ["5--1"]),
        .init("minus of a negative number", .postgres, "select 5 - -1 from t", kept: ["- -1"]),
        .init("block comment", .postgres, "select /* a   b */ 1 from t", kept: ["/* a   b */"]),
        .init("nested block comment", .postgres, "select 1 /* a /* b */ from   where */ from t", kept: ["/* a /* b */ from   where */"]),
        .init("nested block comment", .sqlserver, "select 1 /* a /* b */ from   where */ from t", kept: ["/* a /* b */ from   where */"]),
        .init("optimizer hint", .mysql, "select /*+ MAX_EXECUTION_TIME(1000)  NO_ICP(t) */ a from t", kept: ["SELECT /*+ MAX_EXECUTION_TIME(1000)  NO_ICP(t) */ a"]),
        .init("versioned comment", .mysql, "create table t (a int) /*!50100 partition by hash(a) */;", kept: ["/*!50100 ", " */;"]),
        .init("comment MariaDB skips", .mysql, "select a, /*!50700 b=1, */ c from t", kept: ["/*!50700 ", ", */ c"]),
        .init("versioned comment without a space", .mysql, "select /*!40001 sql_no_cache*/ * from t", kept: ["/*!40001 sql_no_cache*/ *"]),
        .init("MariaDB comment", .mysql, "create table t (a int) /*M!100000 comment='x  y' */", kept: ["/*M!100000 ", "'x  y'", " */"]),
        .init("bracketed name", .sqlserver, "select [Order  Details], [a]]b] from [select from]", kept: ["[Order  Details]", "[a]]b]", "[select from]"]),
        .init("bracketed name", .sqlite, "select [Order  Details] from t", kept: ["[Order  Details]"]),
        .init("array subscript", .postgres, "select a[1], array[1,2] from t", kept: ["a[1]", "array[1,"]),
        .init("backquoted name", .mysql, "select `order  by`, `a``b` from `from`", kept: ["`order  by`", "`a``b`", "`from`"]),
        .init("doubled double quote", .postgres, "select \"a\"\"b\" from \"T  t\"", kept: ["\"a\"\"b\"", "\"T  t\""]),
        .init("variable", .sqlserver, "select @x, @@rowcount, #t.a from #t where a=@x", kept: ["@x,", "@@rowcount,", "#t.a", "FROM #t"]),
        .init("variable", .mysql, "set @x := 1, @@session.sql_mode = ''", kept: ["@x := 1", "@@session.sql_mode"]),
        .init("parameter", .sqlite, "select @x, :y, ?1, $z from t", kept: ["@x,", ":y,", "?1,", "$z"]),
        .init("parameter", .postgres, "select * from t where a = $1 and b = :from", kept: ["$1", ":from"]),
        .init("exponent", .postgres, "select 1.5e-3, 2E+10, .5, 1. from t", kept: ["1.5e-3", "2E+10", ".5", "1. "]),
        .init("exponent", .mysql, "select 1.5e-3 from t", kept: ["1.5e-3"]),
        .init("exponent", .sqlserver, "select 1.5e-3, 0xFF, $1.50 from t", kept: ["1.5e-3", "0xFF", "$1.50"]),
        .init("national string", .sqlserver, "select N'a' from t where b=N'c'", kept: ["N'a'", "N'c'"]),
        .init("national string", .mysql, "select N'a', _utf8mb4'b', x'ff', b'1' from t", kept: ["N'a'", "_utf8mb4'b'", "x'ff'", "b'1'"]),
        .init("escape string", .postgres, "select E'it\\'s  -- x', U&'d\\0061t', B'101' from t", kept: ["E'it\\'s  -- x'", "U&'d\\0061t'", "B'101'"]),
        .init("dollar quote", .postgres, "select $$it's  from$$, $f$ select   1 $f$ from t", kept: ["$$it's  from$$", "$f$ select   1 $f$"]),
        .init("backslash in a string", .mysql, "select 'it\\'s  from', \"a\\\"  b\" from t", kept: ["'it\\'s  from'", "\"a\\\"  b\""]),
        .init("backslash in a string", .postgres, "select 'C:\\', '  from  ' from t", kept: ["'C:\\'", "'  from  '"]),
        .init("backslash in a string", .sqlserver, "select 'C:\\', '  from  ' from t", kept: ["'C:\\'", "'  from  '"]),
        .init("string over two lines", .postgres, "select 'a'\n'b' from t", kept: ["'a'\n'b'"]),
        .init("two strings", .mysql, "select 'a' 'b' from t", kept: ["'a' 'b'"]),
        .init("cast", .postgres, "select a::int, (b)::numeric(10,2) from t", kept: ["a::int", ")::numeric("]),
        .init(
            "JSON operators", .postgres,
            "select a->'k', a->>'k', a#>'{x}', a#>>'{x}', a @> b, a <@ b, a ? 'k', a ?| b, a ?& b, a @? b, a @@ b, a #- b, a || b from t",
            kept: ["a->'k'", "a->>'k'", "a#>'{x}'", "a#>>'{x}'", "a @> b", "a <@ b", "a ? 'k'", "a ?| b", "a ?& b", "a @? b", "a @@ b", "a #- b", "a || b"]
        ),
        .init(
            "pattern and range operators", .postgres, "select * from t where a !~* 'x' and b ~~ 'y' and c -|- d and e <-> f and g &< h and i=-1",
            kept: ["!~* 'x'", "~~ 'y'", "c -|- d", "e <-> f", "g &< h", "i=-1"]
        ),
        .init("JSON operators", .mysql, "select a->'$.k', a->>'$.k' from t where b<=>c", kept: ["a->'$.k'", "a->>'$.k'", "b<=>c"]),
        .init("compound assignment", .sqlserver, "update t set a+=1, b%=2 where c!<3", kept: ["a+=1", "b%=2", "c!<3"]),
        .init("function name", .mysql, "select count(*), count (*) from t", kept: ["count(*)", "count (*)"]),
        .init("function named like a clause", .mysql, "select left(a,2), insert(a,1,2,'x') from t", kept: ["left(a,", "insert(a,"]),
        .init("reserved word after a period", .mysql, "select t.order, t . left from t", kept: ["t.order", "t . left"]),
        .init("batch separator", .sqlserver, "select 1\nGO\nselect 2\ngo 5\nselect 3", kept: ["\nGO\n", "\ngo 5\n"]),
        .init("delimiter command", .mysql, "DELIMITER ;;\ncreate procedure p() begin select 1; end;;\nDELIMITER ;\nselect 2", kept: ["DELIMITER ;;\n", "end;;\nDELIMITER ;\n"]),
        .init("struct and bag", .dynamodb, "insert into \"T\" value {'a':'x  y','b':<<1,2>>}", kept: ["'x  y'", "<<1,", "2>>"]),
        .init("space of its own kind", .sqlite, "select a\u{00A0}b from t", kept: ["a\u{00A0}b"]),
        .init("combining mark after a space", .postgres, "select 'a \u{0301}  b' from t", kept: ["'a \u{0301}  b'"]),
    ]
}

/// Formatting changes the layout and the case of keywords and nothing else.
@Suite("SQL formatter keeps the meaning")
struct SQLFormatterMeaningTests {
    /// Holds without the lexer the formatter reads the text with, so a
    /// mistake shared by the two halves of its own check shows up here.
    private func withoutLayout(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter { !" \t\r\n".unicodeScalars.contains($0) })).lowercased()
    }

    @Test(arguments: FormatterSample.all)
    func keepsWhatWasWritten(_ sample: FormatterSample) {
        let out = formatted(sample.sql, driver: sample.driver)
        #expect(withoutLayout(out) == withoutLayout(sample.sql))
        for part in sample.kept {
            #expect(out.unicodeScalars.contains(part.unicodeScalars), "\(part) is not in: \(out)")
        }
    }

    @Test func keepsTheSecondConditionOfADelete() {
        let out = formatted("delete from t where a = 1 -- note\nand b = 2", driver: .postgres)
        #expect(out == "DELETE\nFROM t\nWHERE a = 1 -- note\n    AND b = 2")
    }

    @Test(arguments: FormatterSample.all)
    func formatsEverySampleOnceAndForAll(_ sample: FormatterSample) {
        let out = formatted(sample.sql, driver: sample.driver)
        guard case .formatted(let once, let reason) = SQLFormatter.format(sample.sql, driver: sample.driver) else {
            Issue.record("Not formatted")
            return
        }
        #expect(once == out)
        // With nothing left to lay out, the statement that is kept is all
        // there is to report.
        let again: SQLFormatter.Outcome = if let reason { .unchanged(reason) } else { .formatted(out) }
        #expect(SQLFormatter.format(out, driver: sample.driver) == again)
    }

    /// A lexer that hands out one operator character at a time does not see
    /// the first of these, and a comparison that skips comments not the last.
    @Test(arguments: [
        ("select a>=1", "select a> =1"),
        ("select N'a'", "select N 'a'"),
        ("select 1.5e-3", "select 1.5e - 3"),
        ("select a::int", "select a: :int"),
        ("select count(a)", "select count (a)"),
        ("select a from t", "select A from t"),
        ("select t.order", "select t.\"order\""),
        ("select 'a'\n'b'", "select 'a' 'b'"),
        ("select 1 -- a\n+ 1", "select 1 -- a + 1"),
        ("select 1 -- a\n+ 1", "select 1 -- b\n+ 1"),
    ])
    func noticesAnotherMeaning(_ before: String, _ after: String) {
        #expect(!SQLFormatter.readsTheSame(before, after, driver: .postgres))
        #expect(SQLFormatter.readsTheSame(before, before, driver: .postgres))
    }

    @Test func noticesABatchSeparatorThatWasNotThere() {
        #expect(!SQLFormatter.readsTheSame("select a, go from t", "select a,\ngo\nfrom t", driver: .sqlserver))
        #expect(SQLFormatter.format("select a, go from t", driver: .sqlserver) == .unchanged(.meaningWouldChange))
        #expect(SQLFormatter.format("select a, delimiter from t", driver: .mysql) != .unchanged(.backslash))
    }

    @Test(arguments: [DriverID.postgres, .mysql, .sqlserver, .sqlite, .libsql, .dynamodb, nil])
    func leavesTextWithoutAnEndAlone(_ driver: DriverID?) {
        for text in ["select 'a from t", "select \"a from t", "select 1 /* a from t"] {
            #expect(SQLFormatter.format(text, driver: driver) == .unchanged(.unterminated))
        }
    }

    /// The rows of a COPY end at a line with `\.`, and a tab parts their
    /// columns.
    @Test func leavesClientCommandsAlone() {
        let copy = "copy t from stdin;\n1\ta\n\\.\nselect 1"
        #expect(SQLFormatter.format(copy, driver: .postgres) == .unchanged(.backslash))
        #expect(SQLFormatter.format("\\d t\nselect 1", driver: .postgres) == .unchanged(.backslash))
    }

    /// Under NO_BACKSLASH_ESCAPES the first string ends after `C:\`. Read with
    /// escapes, one quote too many is left over.
    @Test func leavesStringsAloneThatASettingReadsDifferently() {
        let paths = "select 'C:\\', 'D:\\  from', ' a'"
        #expect(SQLFormatter.format(paths, driver: .mysql) == .unchanged(.unterminated))
    }

    /// Here the quote in the comment closes what is left over, so both
    /// readings are whole, and `  a  b` is a string only in one of them. The
    /// `s` that then touches a string shows that a quote is missing.
    @Test func leavesStringsAloneThatLookWholeEitherWay() {
        let path = "select 'C:\\', '  a  b' -- it's"
        #expect(SQLFormatter.format(path, driver: .mysql) == .unchanged(.unterminated))
        #expect(SQLFormatter.format("select 'C:\\', '  a  b' -- it' s", driver: .mysql) == .unchanged(.meaningWouldChange))
        #expect(formatted("select 'it\\'s',  a  from t -- its", driver: .mysql) == "SELECT 'it\\'s',\n    a\nFROM t -- its")
    }

    /// Each engine ends a string, a comment or a name elsewhere, so without
    /// a connection no layout of these is safe.
    @Test(arguments: ["select 1 # note\n+ 2", "select [order  by] from t", "select 'it\\'s'  from t", "select [a\\b]  from t"])
    func asksForAnEngineWhereTheyDisagree(_ sql: String) {
        #expect(SQLFormatter.format(sql, driver: nil) == .unchanged(.meaningWouldChange))
    }

    @Test(arguments: [
        ("select * from a full join b on full.id = b.id", DriverID.mysql, "full"),
        ("select * from view where view.id = 1", .mysql, "view"),
        ("select offset from offset", .mysql, "offset"),
        ("select limit, returning from offset", .sqlserver, "limit"),
        ("create table t (desc text, offset int)", .sqlite, "desc text"),
        ("select 1 as left", .sqlite, "as left"),
        ("select \u{17F}et from t", .mysql, "\u{17F}et"),
        ("select [a] from t where b = @from and c = :from", .sqlserver, "@from"),
    ])
    func keepsTheCaseOfNames(_ sql: String, _ driver: DriverID, _ name: String) {
        let out = formatted(sql, driver: driver)
        #expect(out.lowercased().contains(name.lowercased()))
        #expect(!out.contains(name.uppercased()))
    }

    @Test(arguments: [DriverID.postgres, .mysql, .sqlserver, .sqlite, nil])
    func writesKeywordsInUpperCase(_ driver: DriverID?) {
        let out = formatted(
            "with x as (select a from t where b not like 'c') select * from x left join y on x.a=y.a order by a desc", driver: driver
        )
        #expect(out == """
        WITH x AS (
            SELECT a
            FROM t
            WHERE b NOT LIKE 'c'
        )
        SELECT *
        FROM x
        LEFT JOIN y
        ON x.a = y.a
        ORDER BY a DESC
        """)
    }

    // MARK: - A selected part

    private func format(_ part: String, in sql: String, driver: DriverID) -> SQLFormatter.Outcome {
        SQLFormatter.format(sql, driver: driver, selection: (sql as NSString).range(of: part))
    }

    @Test func formatsOnlyTheSelectedPart() {
        let sql = "select  1;\nselect a  from t;\nselect  2"
        #expect(format("select a  from t", in: sql, driver: .postgres) == .formatted("SELECT a\nFROM t"))
    }

    /// Read alone, the part would open a string at its last quote.
    @Test func readsASelectionWithTheTextAroundIt() {
        let sql = "select 'x  from  y', a  from t"
        #expect(format("from  y', a  from", in: sql, driver: .postgres) == .formatted("from  y',\n    a\nFROM"))
        #expect(format("x  from", in: sql, driver: .postgres) == .formatted("x  from"))
    }

    /// A gap that reaches out of the selection is not the selection's.
    @Test func keepsTheEdgesOfASelection() {
        let sql = "select a   from t"
        #expect(format("a ", in: sql, driver: .postgres) == .formatted("a "))
    }
}
