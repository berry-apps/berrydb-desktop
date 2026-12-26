import BerryDriverKit
import Foundation
import Testing

@testable import BerryCore

/// The layout itself, and what holds for every layout a person can choose.
@Suite("SQL formatter structure")
struct SQLFormatterStructureTests {
    static let styles: [SQLFormatter.Style] = [2, 4].flatMap { indent in
        [true, false].flatMap { capitals in
            [true, false].map { commasLead in
                var style = SQLFormatter.Style()
                (style.indent, style.uppercasesKeywords, style.commasLead) = (indent, capitals, commasLead)
                return style
            }
        }
    }

    static let structured = """
    with recent as (select id, (select max(d) from days) as last from orders where total > 5 or total is null), old as (select 1)
    select a, case when a between 1 and 2 then 'x' when b in (1,2, 3) then coalesce(a,b) else case a when 1 then 2 end end as kind,
    sum(b) over (partition by c, d order by e rows between unbounded preceding and current row) as s, row_number() over (order by a)
    from recent r left join (select 1 as one) x on x.one = r.id and r.id > 0
    where exists (select 1 from t where t.a = r.a) and (a = 1 or b = 2) and c between 1 and 2
    group by a, b having count(*) > 1 order by case when a = 1 then 0 else 1 end desc, b limit 10
    """

    @Test func caseWithWindowsAndNestedQueriesAreIndented() {
        #expect(formatted(Self.structured, driver: .sqlite) == """
        WITH recent AS (
            SELECT id,
                (
                    SELECT max(d)
                    FROM days
                ) AS last
            FROM orders
            WHERE total > 5
                OR total IS NULL
        ),
        old AS (
            SELECT 1
        )
        SELECT a,
            CASE
                WHEN a BETWEEN 1 AND 2 THEN 'x'
                WHEN b IN (1, 2, 3) THEN coalesce(a, b)
                ELSE CASE a
                    WHEN 1 THEN 2
                END
            END AS kind,
            sum(b) OVER (
                PARTITION BY c, d
                ORDER BY e
                rows BETWEEN unbounded preceding AND current row
            ) AS s,
            row_number() OVER (ORDER BY a)
        FROM recent r
        LEFT JOIN (
            SELECT 1 AS one
        ) x
        ON x.one = r.id
            AND r.id > 0
        WHERE EXISTS (
            SELECT 1
            FROM t
            WHERE t.a = r.a
        )
            AND (a = 1 OR b = 2)
            AND c BETWEEN 1 AND 2
        GROUP BY a,
            b
        HAVING count(*) > 1
        ORDER BY CASE
            WHEN a = 1 THEN 0
            ELSE 1
        END DESC,
            b
        LIMIT 10
        """)
    }

    @Test func theChoicesChangeTheIndentTheCommasAndTheCase() {
        var style = SQLFormatter.Style()
        (style.indent, style.uppercasesKeywords, style.commasLead) = (2, false, true)
        #expect(formatted("Select a, f(b, c), d -- last\nfrom t", driver: .postgres, style: style) == """
        Select a
          , f(b, c)
          , d -- last
        from t
        """)
    }

    @Test func otherStatementsKeepTheirWordsTogether() {
        #expect(formatted("create table t (id int not null, price decimal(10,2), foreign key (id) references u (id) on delete cascade on update set null)")
            == """
            CREATE TABLE t (
                id int NOT NULL,
                price decimal(10, 2),
                foreign key (id) references u (id) ON DELETE cascade ON UPDATE SET NULL
            )
            """)
        #expect(formatted("create index i on t (a, b)", driver: .postgres) == "CREATE INDEX i ON t (a, b)")
        #expect(formatted("grant select, insert on t to u", driver: .postgres) == "grant SELECT, INSERT ON t to u")
        #expect(formatted("insert into t (a,b) values (1,2), (3,4) on duplicate key update a=values(a)", driver: .mysql) == """
        INSERT INTO t (a, b)
        VALUES (1, 2),
            (3, 4)
        ON duplicate key UPDATE a = VALUES (a)
        """)
        #expect(formatted("select extract(year from d), a is distinct from b from t for update", driver: .postgres)
            == "SELECT extract(year FROM d),\n    a IS DISTINCT FROM b\nFROM t for UPDATE")
    }

    @Test func aLongListKeepsItsLines() {
        let list = "SELECT a\nFROM t\nWHERE a IN (1, 2,\n    3, 4)"
        #expect(formatted(list, driver: .postgres) == list)
    }

    @Test func oneEmptyLineBetweenStatementsStays() {
        #expect(formatted("select 1;\n\n\nselect 2;\nselect 3;\n\n-- note\nselect 4", driver: .postgres)
            == "SELECT 1;\n\nSELECT 2;\nSELECT 3;\n\n-- note\nSELECT 4")
    }

    // MARK: - Scripts

    /// T-SQL is written without `;`, so its line breaks and what the lines
    /// begin with are all that shows where a statement starts and which block
    /// it is in.
    @Test func statementsWithoutASemicolonKeepTheirLines() {
        let script = """
        declare @a int
        set @a=1
        if @a = 1
        begin
            select a, b from t where a=1

            -- why
            print @a
            set @a = 2;
            exec p @a
        end
        else
        \tprint 'x'
        select 1 print 2
        """
        let expected = """
        declare @a int
        SET @a = 1
        if @a = 1
        begin
            SELECT a,
                b
            FROM t
            WHERE a = 1

            -- why
            print @a
            SET @a = 2;
            exec p @a
        end
        ELSE
        \tprint 'x'
        SELECT 1
        print 2
        """
        #expect(formatted(script, driver: .sqlserver) == expected)
        #expect(formatted(expected, driver: .sqlserver) == expected)
        // Outside a block, a `;` parts two statements well enough.
        #expect(formatted("if @a = 1\n    set @a=2;\n  select 1", driver: .sqlserver) == "if @a = 1\n    SET @a = 2;\nSELECT 1")
        let oneLine = "DECLARE @a int SET @a = 1 PRINT @a"
        #expect(formatted(oneLine, driver: .sqlserver) == oneLine)
    }

    @Test(arguments: ["//", "$$"])
    func routinesBetweenDelimitersKeepTheirLines(mark: String) {
        func script(_ last: String) -> String {
            """
            delimiter \(mark)
            create procedure a() begin
              select  1;
              end\(mark)

            create procedure b() begin select  2; end \(mark)
            DROP procedure if EXISTS c \(mark)
            create procedure c() begin select  3; end \(mark)
            delimiter ;
            \(last)
            """
        }
        #expect(SQLFormatter.format(script("select  4"), driver: .mysql) == .formatted(script("SELECT 4"), leaving: .routine))
    }

    // MARK: - What is left as it is

    @Test(arguments: [
        ("create procedure p() begin select  1; update t set a=1; end", DriverID.mysql, "delimiter //\n", " //\ndelimiter ;\n"),
        ("create or alter proc p as begin select  1; end", .sqlserver, "", "\nGO\n"),
        ("create trigger g after insert on t begin select  1; end", .sqlite, "", ";\n"),
        ("create function f() returns int as $$ select  1 $$ language sql", .postgres, "", ";\n"),
    ])
    func aRoutineIsKeptAndTheRestFormatted(routine: String, driver: DriverID, before: String, after: String) {
        let outcome = SQLFormatter.format(before + routine + after + "select  2", driver: driver)
        #expect(outcome == .formatted(before + routine + after + "SELECT 2", leaving: .routine))
        #expect(SQLFormatter.format(routine, driver: driver) == .unchanged(.routine))
    }

    /// The end of such a body is a guess, so nothing after it is touched.
    @Test func aRoutineWithoutAKnownEndKeepsTheRestToo() {
        let sql = "create procedure p() begin select  1; end;\nselect  2"
        #expect(SQLFormatter.format("select  0;\n" + sql, driver: .mysql) == .formatted("SELECT 0;\n" + sql, leaving: .routine))
    }

    @Test func aStatementWithoutAnEndIsKeptAndTheRestFormatted() {
        #expect(SQLFormatter.format("select  1;\nselect  'a from t", driver: .postgres)
            == .formatted("SELECT 1;\nselect  'a from t", leaving: .unterminated))
        #expect(SQLFormatter.format("select  1;\nselect  a, go from t", driver: .sqlserver)
            == .formatted("SELECT 1;\nselect  a, go from t", leaving: .meaningWouldChange))
        // It is not part of the selection.
        #expect(SQLFormatter.format("select  1;\nselect  'a", driver: .postgres, selection: NSRange(location: 0, length: 9))
            == .formatted("SELECT 1"))
    }

    /// Any quote before the open one can be the one without a partner. Every
    /// string after that one then reads as code.
    @Test(arguments: [
        "update t set a = 'It's fine' where id = 1;\nupdate t set a = 'x  y; z  select' where id = 2;",
        "update t set a = 'a ' b ; c  d ' where id = 1;\nselect  1",
        "update t set a = \"It\"s ; x  y\" where id = 1;\nselect  1",
        "select  1 as \"a  b\";\nselect  'x",
    ])
    func whatFollowsAQuoteIsKeptWhenOneIsOpen(sql: String) {
        for driver in [DriverID.postgres, .mysql, .sqlserver, .sqlite] {
            #expect(SQLFormatter.format(sql, driver: driver) == .unchanged(.unterminated), "\(driver)")
            #expect(SQLFormatter.format("select  0;\n" + sql, driver: driver)
                == .formatted("SELECT 0;\n" + sql, leaving: .unterminated), "\(driver)")
        }
    }

    /// The time is counted in questions, so the result does not depend on the
    /// machine. The last statement of the text makes Format compare them one
    /// by one.
    @Test func aTextThatTakesTooLongIsLeftAlone() {
        let sql = String(repeating: "select  1;\n", count: 20) + "select  a, go from t"
        func outcome(after limit: Int) -> SQLFormatter.Outcome {
            var asked = 0
            return SQLFormatter.format(sql, driver: .sqlserver, selection: nil, style: .init()) {
                asked += 1
                return asked > limit
            }
        }
        for limit in [0, 1, 2, 12] {
            #expect(outcome(after: limit) == .unchanged(.timeLimit), "\(limit)")
        }
        let whole = String(repeating: "SELECT 1;\n", count: 20) + "select  a, go from t"
        #expect(outcome(after: 1000) == .formatted(whole, leaving: .meaningWouldChange))
    }

    /// MySQL before 8.0 skips the comment, and the `;` in it with it. No
    /// layout can be compared then, however many statements there are.
    @Test func aTextWithoutOneReadingIsLeftAtOnce() {
        let sql = String(repeating: "select  1;\n", count: 50) + "select  1 /*!80000 + 1; select 2 */"
        var asked = 0
        let outcome = SQLFormatter.format(sql, driver: .mysql, selection: nil, style: .init()) {
            asked += 1
            return false
        }
        #expect(outcome == .unchanged(.meaningWouldChange))
        #expect(asked < 5)
    }

    /// With two quotes missing none is open, and `not in` reads as code.
    @Test func whatFollowsAQuoteInsideAWordIsKept() {
        let twice = "update t set a = 'It's  not in', b = 'It's  not in' where id = 1;\nselect  1"
        let before = "update t set a = 'the dogs'  tails', b = 'x  y' where c = 'cats'  tails'"
        for driver in [DriverID.postgres, .mysql, .sqlserver, .sqlite, .dynamodb] {
            for sql in [twice, before] {
                #expect(SQLFormatter.format(sql, driver: driver) == .unchanged(.unterminated), "\(driver)")
                #expect(SQLFormatter.format("select  0;\n" + sql, driver: driver)
                    == .formatted("SELECT 0;\n" + sql, leaving: .unterminated), "\(driver)")
            }
        }
        #expect(formatted("select  date'2026-12-31', 'a'from t where b like'c'", driver: .postgres)
            == "SELECT date'2026-12-31',\n    'a'from t\nWHERE b like'c'")
    }

    // MARK: - Every statement in every layout

    /// Cuts a text without the lexer of the app: literals, quoted names and
    /// comments whole, everything else by character. Only for texts whose
    /// quotes read alike on every engine.
    private static func tokens(_ sql: String) -> [String] {
        let pattern = /'(?:[^']|'')*'|"(?:[^"]|"")*"|`[^`]*`|\$\$.*?\$\$|--[^\n]*|\/\*.*?\*\/|[A-Za-z0-9_@#$]+|[^\sA-Za-z0-9_@#$]+?/
            .dotMatchesNewlines()
        return sql.matches(of: pattern).map { String($0.output) }
    }

    /// Text by text what the rules of each engine make of it, joined from
    /// pieces that meet in ways nobody would write down.
    private static let mixed: [String] = {
        let items = ["a", "t.b", "'it''s  x'", "\"Q  q\"", "-1", "1.5e-3", "f(a,b)", "case when a>=1 then - -2 else 'e' end", "(select  1)",
                     "count(*) over (partition by a order by b desc)", "a <> b", "/* c  c */ a", "$1", "@v", ":name"]
        let ends = ["", " from t", " from t -- note\nwhere a=1", " from t left join u on a=b and c=d where a in (1,2) order by a,b"]
        return items.enumerated().flatMap { number, item in
            ends.map { "select \(item),\(items[(number * 7 + 3) % items.count])  as x\($0)" }
        }
    }()

    @Test(arguments: [DriverID.postgres, .mysql, .sqlserver, .sqlite, .libsql, .dynamodb, nil], styles)
    func onlyWhiteSpaceAndTheCaseOfKeywordsChange(driver: DriverID?, style: SQLFormatter.Style) {
        for sql in Self.mixed + [Self.structured] {
            guard case .formatted(let out, _) = SQLFormatter.format(sql, driver: driver, style: style) else { continue }
            let before = Self.tokens(sql), after = Self.tokens(out)
            #expect(before.count == after.count, "\(out)")
            for (old, new) in zip(before, after) where old != new {
                #expect(style.uppercasesKeywords && SQLFormatterWords.keywords.contains(new) && old.uppercased() == new, "\(old) → \(new)")
            }
            #expect(SQLFormatter.format(out, driver: driver, style: style) == .formatted(out), "\(out)")
        }
    }

    @Test(arguments: FormatterSample.all, styles)
    func eachSampleKeepsItsCharactersInEachLayout(_ sample: FormatterSample, style: SQLFormatter.Style) {
        func characters(_ text: String) -> String {
            String(String.UnicodeScalarView(text.unicodeScalars.filter { !" \t\r\n".unicodeScalars.contains($0) }))
        }
        let out = formatted(sample.sql, driver: sample.driver, style: style)
        if style.uppercasesKeywords {
            #expect(characters(out).lowercased() == characters(sample.sql).lowercased())
        } else {
            #expect(characters(out) == characters(sample.sql))
        }
        #expect(formatted(out, driver: sample.driver, style: style) == out)
    }

    @Test func mostOfTheTextsAreFormatted() {
        let count = Self.mixed.filter { SQLFormatter.format($0, driver: .sqlite) != .unchanged(.meaningWouldChange) }.count
        #expect(count == Self.mixed.count)
    }
}
