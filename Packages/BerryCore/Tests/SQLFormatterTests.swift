import Foundation
import Testing

@testable import BerryCore

@Suite("SQL formatter")
struct SQLFormatterTests {
    @Test func breaksMajorClausesOntoOwnLines() {
        let out = SQLFormatter.format("select id, name from users where id = 1 order by name")
        let lines = out.split(separator: "\n").map(String.init)
        #expect(lines.first == "SELECT id,")
        #expect(lines.contains("FROM users"))
        #expect(lines.contains("WHERE id = 1"))
        #expect(lines.contains("ORDER BY name"))
    }

    @Test func keepsJoinModifierAttachedToJoin() {
        let out = SQLFormatter.format("select * from a left join b on a.id = b.a_id")
        #expect(out.contains("LEFT JOIN b"))
        // The JOIN clause head must break onto its own line.
        #expect(out.contains("\nLEFT JOIN"))
    }

    @Test func preservesStringLiteralsVerbatim() {
        let out = SQLFormatter.format("select 'from where select' as note")
        #expect(out.contains("'from where select'"))
        // Keywords inside the string must not be uppercased or broken.
        #expect(!out.contains("'FROM"))
    }

    @Test func indentsParenthesisedGroups() {
        let out = SQLFormatter.format("select * from t where id in (1, 2, 3)")
        #expect(out.contains("("))
        #expect(out.contains("1,"))
    }

    @Test func uppercasesBareKeywordsOnly() {
        let out = SQLFormatter.format("select distinct a from t")
        #expect(out.contains("DISTINCT"))
        #expect(out.contains("a"))
    }

    @Test func emptyInputRoundTrips() {
        #expect(SQLFormatter.format("") == "")
        #expect(SQLFormatter.format("   ") == "")
    }

    @Test func lineCommentSurvives() {
        let out = SQLFormatter.format("select 1 -- trailing note\nfrom t")
        #expect(out.contains("-- trailing note"))
    }

    /// Multi-char operators must survive formatting intact — splitting them
    /// (`>=`→`> =`, `::`→`: :`) produced SQL that no longer executed.
    @Test func keepsMultiCharOperatorsIntact() {
        #expect(SQLFormatter.format("select * from t where a >= 1 and b <= 2")
            .contains("a >= 1"))
        #expect(SQLFormatter.format("select * from t where a >= 1 and b <= 2")
            .contains("b <= 2"))
        #expect(SQLFormatter.format("select * from t where a <> 1").contains("a <> 1"))
        #expect(SQLFormatter.format("select * from t where a != 1").contains("a != 1"))
        // Cast binds tight; concatenation stays intact.
        #expect(SQLFormatter.format("select id::text from t").contains("id::text"))
        #expect(SQLFormatter.format("select a || b from t").contains("a || b"))
        // JSON path operators (Postgres) stay tight and unbroken.
        #expect(SQLFormatter.format("select data->>'k' from t").contains("data->>'k'"))
    }

    /// A formatted statement must not gain spaces that break tokens the parser
 /// reads as a unit — the whole point of the fix.
    @Test func formattedOutputHasNoBrokenOperators() {
        let out = SQLFormatter.format("select * from t where a>=1 and c::int=b->>'x'")
        for broken in ["> =", "< =", ": :", "- >", "| |", "> >"] {
            #expect(!out.contains(broken), "formatter split an operator: \(broken)")
        }
    }

    @Test func functionCallHasNoSpaceAfterParen() {
        let out = SQLFormatter.format("select count(*) from t")
        #expect(out.contains("count(*)"))
    }

    /// SELECT columns after the first should be indented under the clause, not
    /// flush with the keywords — the readability fix.
    @Test func indentsSelectListContinuation() {
        let out = SQLFormatter.format("select id, name, email from users")
        let lines = out.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        #expect(lines.first == "SELECT id,")
        #expect(lines.contains("    name,"))
        #expect(lines.contains("    email"))
        #expect(lines.contains("FROM users"))
    }

    // MARK: - The statement stays the same

    /// The code on the line after a `--` comment used to end up in it, and a
    /// DELETE lost a condition.
    @Test func codeAfterALineCommentStaysCode() {
        #expect(SQLFormatter.format("delete from t where a = 1 -- old ones\nand b = 2")
            == "DELETE\nFROM t\nWHERE a = 1 -- old ones\nAND b = 2")
        #expect(SQLFormatter.format("select a, -- first\nb from t") == "SELECT a, -- first\n    b\nFROM t")
        #expect(SQLFormatter.format("select 1 -- end\n") == "SELECT 1 -- end")
    }

    @Test(arguments: [
        "[Order Details]", "[select from]", "[dbo].[Order Details]", "\"a\"\"b  c\".\"d\"", "a.order",
        "@x", "@from", "@@ROWCOUNT", ":from", "$1", "1.5e-3", "-1", "x- -1", "N'a  b'", "E'a'", "x'0F'", "'it''s  a'",
        "'C:\\dir'", "a[1]", "ARRAY['x  y', 'b']", "b::text", "c->>'k'", "d @> e", "(r).f", "f(x)::int", "count (*)",
        "/* from  x */", "/*! 1 */", "a*2", "t.*", "(a)*-1", "a*=b", "x *= 2", "a *<> b",
    ])
    func keepsTogetherWhatBelongsTogether(expression: String) {
        #expect(SQLFormatter.formatted("select \(expression) from t") == "SELECT \(expression)\nFROM t")
    }

    /// MySQL ends such a line where it ends, SQL Server and PostgreSQL read
    /// on, so it keeps both its text and its end.
    @Test func aLineWithAHashStaysAsItIs() {
        #expect(SQLFormatter.formatted("select * from #tmp where a=1\nand b=2") == "SELECT *\nFROM #tmp where a=1\nAND b = 2")
        #expect(SQLFormatter.formatted("select 1 # it's\n, 'a' from t") == nil)
    }

    /// A long rule is read once, not once for each of its characters.
    @Test(.timeLimit(.minutes(1)), arguments: ["#", "-"]) func aLongRuleIsQuick(character: String) {
        let rule = String(repeating: character, count: 40_000)
        #expect(SQLFormatter.formatted(rule + "\nselect 1") == rule + "\nSELECT 1")
        #expect(SQLFormatter.formatted("--- it's\nselect 1") == "--- it's\nSELECT 1")
    }

    /// PostgreSQL joins two strings only over a line break.
    @Test func stringsOnTwoLinesStayOnTwoLines() {
        #expect(SQLFormatter.formatted("select 'a'\n'b'") == "SELECT 'a'\n'b'")
    }

    /// Where engines disagree on what is a string or a comment, or a client
    /// reads the text by line, it stays as it is.
    @Test(arguments: [
        "select 'it\\'s  a' from t", "select 'C:\\dir\\' from t", "select 'abc", "-- c\rselect 'a\n  b', 'c'", "select \"abc", "select /* abc",
        "/* a /* b */ c */ select 1", "select a--'b\n  c' from t", "select ARRAY[[1, 2], [3, 4]]", "select [a]]b]  from t",
        "create function f() as $$ begin  x; end $$", "select 2*$$a  b$$", "select 1\nGO\nselect 2", "DELIMITER //\nselect 1//", "select a, go from t", "\\d  t",
    ])
    func leavesDoubtfulTextAlone(sql: String) {
        #expect(SQLFormatter.formatted(sql) == nil)
        #expect(SQLFormatter.format(sql) == sql)
    }

    /// The selection is read as part of the text around it.
    @Test func aSelectionInsideACommentOrAStringIsLeftAlone() {
        func format(_ part: String, in sql: String) -> String? {
            SQLFormatter.formatted(sql, selection: (sql as NSString).range(of: part))
        }
        #expect(format("the old from t", in: "select 1 -- drop the old from t\nfrom t") == nil)
        #expect(format("x  y' and z = 'p  q", in: "select 'x  y' and z = 'p  q'") == nil)
        #expect(format("from x", in: "select @from x") == nil)
        #expect(format("select a -- c\n", in: "select a -- c\nfrom t") == "SELECT a -- c\n")
        #expect(format(" select a from t;", in: "select 1; select a from t; select 2") == " SELECT a\nFROM t;")
    }

    @Test func formattingTwiceChangesNothingMore() {
        let sql = """
        select a, -- first
          b /* second */, count(*) from t left join [Order Details] o on t.id=o.id
        where a=1 and b in (select 1 from x -- inner
        ) order by a;update t set a=-1
        """
        let once = SQLFormatter.formatted(sql)
        #expect(once != nil)
        #expect(once.flatMap { SQLFormatter.formatted($0) } == once)
    }
}
