import BerryDriverKit
import Testing

@testable import BerryCore

@Suite("Language and body of a PostgreSQL routine")
struct PostgresRoutineTextTests {
    private func read(_ text: String) -> (language: String?, body: String?) {
        let tokens = SQLLexer.lex(text, driver: .postgres).statements.flatMap(\.tokens)
        let found = PostgresRoutineText(tokens, in: text)
        let body: String? = switch found.body {
        case .text(let place)?: tokens[place].text(in: text)
        case .statements(let place)?: "from " + tokens[place].text(in: text)
        case nil: nil
        }
        return (found.language, body)
    }

    @Test func theBodyStandsBehindAS() {
        let head = "CREATE FUNCTION f(a int DEFAULT 1) RETURNS TABLE (language text) "
        for (text, language, body) in [
            (head + "LANGUAGE plpgsql AS $x$ BEGIN END $x$", "plpgsql", "$x$ BEGIN END $x$"),
            (head + "AS 'SELECT 1' LANGUAGE SQL STRICT", "SQL", "'SELECT 1'"),
            (head + "LANGUAGE \"plpgsql\" AS E'a'", "plpgsql", "E'a'"),
            (head + "LANGUAGE 'c' AS 'lib', 'name'", "c", "'lib'"),
        ] {
            let found = read(text)
            #expect(found.language == language && found.body == body, "\(text)")
        }
    }

    @Test func aBodyCanBeWrittenWithoutQuotes() {
        let block = read("CREATE PROCEDURE p() LANGUAGE sql BEGIN ATOMIC SELECT 1 AS \"a\"; END")
        #expect(block.language == "sql" && block.body == "from BEGIN")
        let result = read("CREATE FUNCTION f() RETURNS int LANGUAGE sql RETURN 1")
        #expect(result.language == "sql" && result.body == "from RETURN")
    }

    /// PostgreSQL reserves neither word, and a block of PL/pgSQL can create a
    /// function.
    @Test func beginAndReturnCanStandInFrontOfTheBody() {
        let rest = "() RETURNS int LANGUAGE plperl AS $x$ 1 $x$"
        for head in [
            "CREATE FUNCTION begin", "CREATE FUNCTION app.return", "CREATE PROCEDURE return", "BEGIN CREATE FUNCTION f",
            "CREATE FUNCTION f() RETURNS SETOF return LANGUAGE plperl AS $x$ 1 $x$; CREATE FUNCTION g",
        ] {
            let found = read(head + rest)
            #expect(found.language == "plperl" && found.body == "$x$ 1 $x$", "\(head)")
        }
        let result = read("CREATE FUNCTION return() RETURNS int LANGUAGE sql RETURN 1")
        #expect(result.language == "sql" && result.body == "from RETURN")
    }

    @Test func aBlockCanNameItsLanguage() {
        let plain = read("DO $$ BEGIN END $$; SELECT 1 AS 'x'")
        #expect(plain.language == nil && plain.body == "$$ BEGIN END $$")
        let first = read("DO LANGUAGE plperl 'x'")
        #expect(first.language == "plperl" && first.body == "'x'")
        let last = read("DO 'x' LANGUAGE plperl")
        #expect(last.language == "plperl" && last.body == "'x'")
        let parts = read("DO 'x'\n'y' LANGUAGE plperl")
        #expect(parts.language == "plperl")
    }

    @Test func aTextWithoutALanguageIsNoBody() {
        #expect(read("CREATE PROCEDURE p() SELECT 1 AS 'total'").body == nil)
        #expect(read("").body == nil)
        #expect(read("CREATE FUNCTION f() RETURNS int LANGUAGE").language == nil)
    }
}
