import Foundation
import Testing
@testable import BerryCore

@Suite("SQLStreamReader Tests")
struct SQLStreamReaderTests {
    @Test("Stream parses simple semicolon-delimited statements across chunks")
    func testSimpleStatements() async throws {
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("test_\(UUID().uuidString).sql")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let script = "CREATE TABLE users (id INT);\nINSERT INTO users VALUES (1);\nSELECT * FROM users;"
        try script.write(to: tempURL, atomically: true, encoding: .utf8)

        var statements: [String] = []
        for try await stmt in SQLStreamReader.statements(from: tempURL, syntax: .postgres, chunkSize: 16) {
            statements.append(stmt.sql)
        }

        #expect(statements.count == 3)
        #expect(statements[0] == "CREATE TABLE users (id INT)")
        #expect(statements[1] == "INSERT INTO users VALUES (1)")
        #expect(statements[2] == "SELECT * FROM users")
    }

    @Test("Stream correctly preserves dollar-quoted blocks without early splitting")
    func testDollarQuoting() async throws {
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("test_dollar_\(UUID().uuidString).sql")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let script = """
        CREATE FUNCTION test_func() RETURNS void AS $$
        BEGIN
            INSERT INTO audit_log VALUES ('semicolon; inside; body');
        END;
        $$ LANGUAGE plpgsql;
        SELECT 1;
        """
        try script.write(to: tempURL, atomically: true, encoding: .utf8)

        var statements: [String] = []
        for try await stmt in SQLStreamReader.statements(from: tempURL, syntax: .postgres, chunkSize: 32) {
            statements.append(stmt.sql)
        }

        #expect(statements.count == 2)
        #expect(statements[0].contains("INSERT INTO audit_log"))
        #expect(statements[1] == "SELECT 1")
    }

    @Test("Stream correctly handles comments and escaped quotes split across tiny chunk boundaries")
    func testCommentsAndQuotesCrossingChunkBoundaries() async throws {
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("test_chunk_splits_\(UUID().uuidString).sql")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let script = """
        -- line comment with ; inside
        SELECT 'O''Reilly' AS author, 'escaped '' quote ; here' AS title;
        /* multi-line
           comment with ; semicolon */
        SELECT 2;
        """
        try script.write(to: tempURL, atomically: true, encoding: .utf8)

        for chunkSize in [3, 4, 7, 8] {
            var statements: [String] = []
            for try await stmt in SQLStreamReader.statements(from: tempURL, syntax: .postgres, chunkSize: chunkSize) {
                statements.append(stmt.sql)
            }
            #expect(statements.count == 2)
            #expect(statements[0].contains("O''Reilly"))
            #expect(statements[0].contains("escaped '' quote ; here"))
            #expect(statements[1].contains("SELECT 2"))
        }
    }

    @Test("Stream accurately reports line number and byte offset at first non-whitespace character")
    func testLineNumberAndByteOffsetAccuracy() async throws {
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("test_offsets_\(UUID().uuidString).sql")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let script = "CREATE TABLE users (id INT);\n\n    SELECT 2;\n\nSELECT 3;"
        let scriptData = script.data(using: .utf8)!
        try scriptData.write(to: tempURL)

        var statements: [SQLStreamStatement] = []
        for try await stmt in SQLStreamReader.statements(from: tempURL, syntax: .postgres, chunkSize: 16) {
            statements.append(stmt)
        }

        #expect(statements.count == 3)
        #expect(statements[0].lineNumber == 1)
        #expect(statements[0].byteOffset == 0)
        #expect(statements[0].sql == "CREATE TABLE users (id INT)")

        #expect(statements[1].lineNumber == 3)
        let prefix1 = "CREATE TABLE users (id INT);\n\n    "
        #expect(statements[1].byteOffset == prefix1.utf8.count)
        #expect(statements[1].sql == "SELECT 2")

        #expect(statements[2].lineNumber == 5)
        let prefix2 = "CREATE TABLE users (id INT);\n\n    SELECT 2;\n\n"
        #expect(statements[2].byteOffset == prefix2.utf8.count)
        #expect(statements[2].sql == "SELECT 3")
    }

    @Test("Stream handles multi-byte UTF-8 international characters split across chunk boundaries")
    func testMultiByteUTF8Strings() async throws {
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("test_utf8_\(UUID().uuidString).sql")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let script = "INSERT INTO t VALUES ('Hello 世界 🌍 日本語 café');\nSELECT '🎉 BerryDB' AS brand;"
        try script.write(to: tempURL, atomically: true, encoding: .utf8)

        for chunkSize in [3, 4, 5, 8, 32] {
            var statements: [SQLStreamStatement] = []
            for try await stmt in SQLStreamReader.statements(from: tempURL, syntax: .postgres, chunkSize: chunkSize) {
                statements.append(stmt)
            }
            #expect(statements.count == 2)
            #expect(statements[0].sql == "INSERT INTO t VALUES ('Hello 世界 🌍 日本語 café')")
            #expect(statements[1].sql == "SELECT '🎉 BerryDB' AS brand")

            let expectedOffset2 = "INSERT INTO t VALUES ('Hello 世界 🌍 日本語 café');\n".utf8.count
            #expect(statements[1].byteOffset == expectedOffset2)
        }
    }

    @Test("Stream throws invalidEncoding error on non-UTF8 corrupted bytes")
    func testInvalidUTF8ThrowsError() async throws {
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("test_invalid_utf8_\(UUID().uuidString).sql")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        var data = "SELECT 1; ".data(using: .utf8)!
        data.append(contentsOf: [0xFF, 0xFE, 0xFD, 0xFC, 0xFB])
        try data.write(to: tempURL)

        var didCatchInvalidEncoding = false
        do {
            for try await _ in SQLStreamReader.statements(from: tempURL, syntax: .postgres, chunkSize: 8) {}
        } catch let error as SQLStreamError {
            if case .invalidEncoding = error {
                didCatchInvalidEncoding = true
            }
        } catch {
            // Other error
        }

        #expect(didCatchInvalidEncoding)
    }

    @Test("Stream parses single quotes escaped with backslash (e.g. MySQL dump)")
    func testBackslashEscapedQuotes() async throws {
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("test_escaped_quotes_\(UUID().uuidString).sql")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let sql = "INSERT INTO books (title) VALUES ('It\\'s a great book; really!'); SELECT 2;"
        try sql.write(to: tempURL, atomically: true, encoding: .utf8)

        var statements: [SQLStreamStatement] = []
        for try await stmt in SQLStreamReader.statements(from: tempURL, syntax: .mysql, chunkSize: 16) {
            statements.append(stmt)
        }

        #expect(statements.count == 2)
        #expect(statements[0].sql == "INSERT INTO books (title) VALUES ('It\\'s a great book; really!')")
        #expect(statements[1].sql == "SELECT 2")
    }

    // MARK: - Standard syntax pinned at tiny chunk sizes

    @Test("Tagged dollar quotes and positional parameters split the same at every chunk size")
    func dollarQuotesAndParametersAtTinyChunks() async throws {
        let script = "CREATE FUNCTION f() RETURNS int AS $fn$ SELECT 1; $fn$ LANGUAGE sql;\nSELECT $1, $2;\n-- c;\nSELECT 3"
        for chunkSize in [1, 2, 3, 5, 64] {
            let statements = try await Self.split(Data(script.utf8), syntax: .postgres, chunkSize: chunkSize)
            #expect(statements.map(\.sql) == [
                "CREATE FUNCTION f() RETURNS int AS $fn$ SELECT 1; $fn$ LANGUAGE sql",
                "SELECT $1, $2",
                "SELECT 3",
            ])
        }
    }

    @Test("Each driver splits with its own syntax")
    func syntaxPerDriver() {
        #expect(SQLStreamReader.Syntax(driver: .postgres) == .postgres)
        #expect(SQLStreamReader.Syntax(driver: .sqlite) == .sqlite)
        #expect(SQLStreamReader.Syntax(driver: .libsql) == .sqlite)
        #expect(SQLStreamReader.Syntax(driver: .mysql) == .mysql)
        #expect(SQLStreamReader.Syntax(driver: .sqlserver) == .sqlserver)
    }

    // MARK: - PostgreSQL syntax

    /// `$` continues an identifier in PostgreSQL (`ident_cont` in
    /// src/fe_utils/psqlscan.l), so `a$b$c` is a name, not a dollar quote.
    @Test("A $ inside an identifier opens no dollar quote")
    func dollarInsideIdentifier() async throws {
        let script = "SELECT a$b$c FROM t; SELECT ';';\nSELECT $q$x;$q$;"
        for syntax in [SQLStreamReader.Syntax.postgres, .standard] {
            for chunkSize in [1, 2, 64] {
                let statements = try await Self.split(Data(script.utf8), syntax: syntax, chunkSize: chunkSize)
                #expect(statements.map(\.sql) == ["SELECT a$b$c FROM t", "SELECT ';'", "SELECT $q$x;$q$"])
            }
        }
    }

    /// psql looks for the closing tag only after the opening one
    /// (`xdolq` in src/fe_utils/psqlscan.l), so in `$a$a$ ; $a$` the body
    /// is `a$ ; ` and `$$$$` is an empty string.
    @Test("A dollar quote closes only after its opening tag")
    func dollarQuoteClosesAfterItsTag() async throws {
        let script = "SELECT $a$a$ ; $a$; SELECT $$$$; SELECT 2;"
        for chunkSize in [1, 2, 3, 64] {
            let statements = try await Self.split(Data(script.utf8), syntax: .postgres, chunkSize: chunkSize)
            #expect(statements.map(\.sql) == ["SELECT $a$a$ ; $a$", "SELECT $$$$", "SELECT 2"])
        }
    }

    /// PostgreSQL block comments nest
    /// (https://www.postgresql.org/docs/current/sql-syntax-lexical.html#SQL-SYNTAX-COMMENTS).
    @Test("A nested block comment ends at its outermost */")
    func postgresNestedBlockComments() async throws {
        let script = "/* x /* y */ ; */\nSELECT 1 /* a /* b */ ; */; SELECT 2 /*/ c */;"
        for chunkSize in [1, 2, 3, 64] {
            let statements = try await Self.split(Data(script.utf8), syntax: .postgres, chunkSize: chunkSize)
            #expect(statements.map(\.sql) == ["SELECT 1 /* a /* b */ ; */", "SELECT 2 /*/ c */"])
            #expect(statements.map(\.lineNumber) == [2, 2])
        }
    }

    /// pg_dump 18 writes `SET standard_conforming_strings = on;` and a value
    /// ending in a backslash as `'C:\'`.
    @Test("A backslash escapes only in E strings while standard_conforming_strings is on")
    func postgresBackslashOnlyEscapesInEStrings() async throws {
        let script = #"""
        INSERT INTO t VALUES ('C:\');
        SELECT E'it\'s; x', e'\\', "a\";
        SET standard_conforming_strings = off;
        SELECT 'it\'s; y';
        SET SESSION standard_conforming_strings TO 'on';
        SELECT 'D:\';
        SELECT 3;
        """#
        for chunkSize in [1, 2, 3, 64] {
            let statements = try await Self.split(Data(script.utf8), syntax: .postgres, chunkSize: chunkSize)
            #expect(statements.map(\.sql) == [
                #"INSERT INTO t VALUES ('C:\')"#,
                #"SELECT E'it\'s; x', e'\\', "a\""#,
                "SET standard_conforming_strings = off",
                #"SELECT 'it\'s; y'"#,
                "SET SESSION standard_conforming_strings TO 'on'",
                #"SELECT 'D:\'"#,
                "SELECT 3",
            ])
        }
    }

    /// The shape of a plain dump from pg_dump 18.7 with --inserts, which
    /// brackets its output with the psql commands \restrict and \unrestrict.
    @Test("pg_dump's restrict commands and comments before a statement are not sent")
    func pgDumpRestrictCommandsAreSkipped() async throws {
        let script = #"""
        --
        -- PostgreSQL database dump
        --

        \restrict WljKzLEpobZeO2aKH4hau07Okb7aDFd8gVka248PlmZ1jcslVQfiAvArqByKZ7x

        -- Dumped by pg_dump version 18.7

        SET standard_conforming_strings = on;

        --
        -- Data for Name: t; Type: TABLE DATA; Schema: public; Owner: postgres
        --

        INSERT INTO public.t VALUES (2, 'C:\');


        --
        -- PostgreSQL database dump complete
        --

        \unrestrict WljKzLEpobZeO2aKH4hau07Okb7aDFd8gVka248PlmZ1jcslVQfiAvArqByKZ7x

        """#
        for chunkSize in [1, 2, 3, 64] {
            let statements = try await Self.split(Data(script.utf8), syntax: .postgres, chunkSize: chunkSize)
            #expect(statements.map(\.sql) == [
                "SET standard_conforming_strings = on",
                #"INSERT INTO public.t VALUES (2, 'C:\')"#,
            ])
            #expect(statements.map(\.lineNumber) == [9, 15])
        }
    }

    /// pg_dump 18.7 without --inserts writes table data this way.
    @Test("COPY FROM stdin stops the import with its line, after the statements before it")
    func copyFromStdinIsRefused() async throws {
        let script = "SET client_encoding = 'UTF8';\n\n--\n-- Data\n--\n\nCOPY public.t (a, b) FROM stdin;\n1\tit's; here\n\\.\n\nSELECT 1;\n"
        for chunkSize in [1, 3, 64] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("copy_\(UUID().uuidString).sql")
            try Data(script.utf8).write(to: url)
            defer { try? FileManager.default.removeItem(at: url) }
            var received: [String] = []
            await #expect(throws: SQLStreamError.copyFromStandardInput(lineNumber: 7)) {
                for try await statement in SQLStreamReader.statements(from: url, syntax: .postgres, chunkSize: chunkSize) {
                    received.append(statement.sql)
                }
            }
            #expect(received == ["SET client_encoding = 'UTF8'"])
        }
    }

    /// A routine with an SQL-standard body, PostgreSQL 14 and later
    /// (https://www.postgresql.org/docs/current/sql-createfunction.html),
    /// whose body statements end in `;` before the routine's own END.
    @Test("A BEGIN ATOMIC routine body stays in its CREATE statement")
    func postgresBeginAtomicBody() async throws {
        let script = "CREATE FUNCTION public.f() RETURNS integer\n    LANGUAGE sql\n    BEGIN ATOMIC\n SELECT 1;\n"
            + " SELECT CASE WHEN true THEN 2 ELSE 3 END;\nEND;\n"
            + "create or replace procedure p(a int default (1)) begin atomic insert into t values (a); end;\n"
            + "CREATE FUNCTION g() RETURNS int AS $$ BEGIN RETURN 1; END; $$ LANGUAGE plpgsql;\n"
            + "BEGIN;\nSELECT 4;\nEND;\n"
        for chunkSize in [1, 2, 3, 64] {
            let statements = try await Self.split(Data(script.utf8), syntax: .postgres, chunkSize: chunkSize)
            #expect(statements.map(\.sql) == [
                "CREATE FUNCTION public.f() RETURNS integer\n    LANGUAGE sql\n    BEGIN ATOMIC\n SELECT 1;\n"
                    + " SELECT CASE WHEN true THEN 2 ELSE 3 END;\nEND",
                "create or replace procedure p(a int default (1)) begin atomic insert into t values (a); end",
                "CREATE FUNCTION g() RETURNS int AS $$ BEGIN RETURN 1; END; $$ LANGUAGE plpgsql",
                "BEGIN",
                "SELECT 4",
                "END",
            ])
        }
    }

    @Test("Other psql commands stop the import with their name and line")
    func otherPsqlCommandsAreRefused() async throws {
        let script = "SELECT 1;\n\\connect other\nSELECT 2;\n"
        await #expect(throws: SQLStreamError.psqlCommand("connect", lineNumber: 2)) {
            _ = try await Self.split(Data(script.utf8), syntax: .postgres, chunkSize: 4)
        }
        let connect = try #require(SQLStreamError.psqlCommand("connect", lineNumber: 2).errorDescription)
        #expect(connect.contains("--create") && connect.contains("restore this file with psql"))
        let other = try #require(SQLStreamError.psqlCommand("set", lineNumber: 2).errorDescription)
        #expect(!other.contains("--create") && other.contains("Restore this file with psql"))
    }

    /// psql 18 tells COPY FROM STDIN from its first unquoted words outside
    /// parentheses, and so does the reader; STDOUT after FROM is read as
    /// STDIN, as the server's grammar does not tell them apart.
    @Test("Only COPY … FROM stdin in the statement's own words is refused")
    func copyFromStdinIsReadFromWords() async throws {
        let script = "COPY t FROM '/x/from stdin.csv';\nCOPY (SELECT 'from stdin') TO STDOUT;\n"
            + "COPY t TO STDOUT;\nCOPYRIGHT FROM stdin;\nCOPY \"from\" FROM 'f';\n"
        for chunkSize in [1, 3, 64] {
            let statements = try await Self.split(Data(script.utf8), syntax: .postgres, chunkSize: chunkSize)
            #expect(statements.count == 5)
        }
        for (script, line) in [
            ("SELECT 1;\ncopy t from STDIN with (format csv);\n", 2),
            ("COPY BINARY s.t (a, b) FROM stdin;", 1),
            ("COPY t FROM STDOUT", 1),
        ] {
            await #expect(throws: SQLStreamError.copyFromStandardInput(lineNumber: line)) {
                _ = try await Self.split(Data(script.utf8), syntax: .postgres, chunkSize: 2)
            }
        }
    }

    // MARK: - SQLite syntax

    @Test("SQLite strings take no backslash escapes and $ starts no quote")
    func sqliteBackslashAndDollar() async throws {
        let script = #"""
        INSERT INTO t VALUES ('C:\');
        SELECT "a\", :p, $x$y;
        SELECT 3;
        """#
        for chunkSize in [1, 2, 64] {
            let statements = try await Self.split(Data(script.utf8), syntax: .sqlite, chunkSize: chunkSize)
            #expect(statements.map(\.sql) == [
                #"INSERT INTO t VALUES ('C:\')"#,
                #"SELECT "a\", :p, $x$y"#,
                "SELECT 3",
            ])
        }
    }

    /// `sqlite3_complete` reads `[…]` as one identifier (src/complete.c).
    @Test("A SQLite bracket identifier holds its ; and END")
    func sqliteBracketIdentifier() async throws {
        let script = "SELECT [a;b] FROM t;\nCREATE TRIGGER tr AFTER INSERT ON t BEGIN SELECT [x; end;]; END;\nSELECT 3;"
        for chunkSize in [1, 2, 64] {
            let statements = try await Self.split(Data(script.utf8), syntax: .sqlite, chunkSize: chunkSize)
            #expect(statements.map(\.sql) == [
                "SELECT [a;b] FROM t",
                "CREATE TRIGGER tr AFTER INSERT ON t BEGIN SELECT [x; end;]; END",
                "SELECT 3",
            ])
        }
    }

    /// The trigger line is what `.dump` of sqlite3 3.54.0 writes; a `CASE …
    /// END;` inside the body does not end the trigger, only `; END;` does.
    @Test("A SQLite trigger body is one statement through its final END")
    func sqliteTriggerRunsToEnd() async throws {
        let script = """
        CREATE TABLE log(m);
        CREATE TRIGGER tr AFTER INSERT ON t BEGIN INSERT INTO log VALUES ('a; b'); UPDATE log SET m = CASE WHEN m IS NULL THEN 'x' ELSE m END; END;
        create temporary trigger "t2" before delete on t begin delete from log; end /* c */ ;
        SELECT 'end';
        COMMIT;
        """
        for chunkSize in [1, 2, 3, 64] {
            let statements = try await Self.split(Data(script.utf8), syntax: .sqlite, chunkSize: chunkSize)
            #expect(statements.map(\.sql) == [
                "CREATE TABLE log(m)",
                "CREATE TRIGGER tr AFTER INSERT ON t BEGIN INSERT INTO log VALUES ('a; b'); UPDATE log SET m = CASE WHEN m IS NULL THEN 'x' ELSE m END; END",
                "create temporary trigger \"t2\" before delete on t begin delete from log; end /* c */",
                "SELECT 'end'",
                "COMMIT",
            ])
        }
    }

    // MARK: - MySQL syntax

    /// A trigger as mysqldump 8.4.13 writes it with --triggers: the client
    /// command DELIMITER switches the terminator, and the body's own
    /// semicolons sit inside a versioned comment.
    @Test("mysqldump trigger: DELIMITER lines are not statements")
    func mysqldumpTrigger() async throws {
        let script = """
        /*!50003 SET sql_mode              = 'NO_ENGINE_SUBSTITUTION' */ ;
        DELIMITER ;;
        /*!50003 CREATE*/ /*!50017 DEFINER=`root`@`localhost`*/ /*!50003 TRIGGER `trg` AFTER INSERT ON `parent` FOR EACH ROW BEGIN
          INSERT INTO audit (msg) VALUES (CONCAT('inserted; ', NEW.id));
        END */;;
        DELIMITER ;
        /*!50003 SET sql_mode              = @saved_sql_mode */ ;

        """
        for chunkSize in [1, 2, 3, 7, 64] {
            let statements = try await Self.split(Data(script.utf8), syntax: .mysql, chunkSize: chunkSize)
            #expect(statements.map(\.sql) == [
                "/*!50003 SET sql_mode              = 'NO_ENGINE_SUBSTITUTION' */",
                "/*!50003 CREATE*/ /*!50017 DEFINER=`root`@`localhost`*/ /*!50003 TRIGGER `trg` AFTER INSERT ON `parent` FOR EACH ROW BEGIN\n  INSERT INTO audit (msg) VALUES (CONCAT('inserted; ', NEW.id));\nEND */",
                "/*!50003 SET sql_mode              = @saved_sql_mode */",
            ])
            #expect(statements.map(\.lineNumber) == [1, 3, 7])
        }
    }

    /// A routine as mysqldump 8.4.13 writes it with --routines: the body is
    /// plain SQL, so only the switched terminator keeps it in one piece.
    @Test("mysqldump routine: semicolons inside the body do not end it")
    func mysqldumpRoutine() async throws {
        let script = """
        DELIMITER ;;
        CREATE DEFINER=`root`@`localhost` PROCEDURE `p_count`(IN lim INT, OUT n INT)
        BEGIN
          SELECT COUNT(*) INTO n FROM bulk WHERE id <= lim;
          -- comment; with semicolon
          SET n = n + 0;
        END ;;
        DELIMITER ;
        SELECT 1;
        """
        for chunkSize in [1, 2, 3, 7, 64] {
            let statements = try await Self.split(Data(script.utf8), syntax: .mysql, chunkSize: chunkSize)
            #expect(statements.map(\.sql) == [
                """
                CREATE DEFINER=`root`@`localhost` PROCEDURE `p_count`(IN lim INT, OUT n INT)
                BEGIN
                  SELECT COUNT(*) INTO n FROM bulk WHERE id <= lim;
                  -- comment; with semicolon
                  SET n = n + 0;
                END
                """,
                "SELECT 1",
            ])
        }
    }

    @Test("A multi-character delimiter such as $$ ends statements, in any letter case of DELIMITER")
    func dollarDelimiter() async throws {
        let script = "delimiter $$\nCREATE FUNCTION f() RETURNS INT DETERMINISTIC BEGIN RETURN 1; END$$\nSELECT 2$$\nDelimiter ;\nSELECT a$b$c FROM t;\nSELECT 3;"
        for chunkSize in [1, 2, 3, 64] {
            let statements = try await Self.split(Data(script.utf8), syntax: .mysql, chunkSize: chunkSize)
            #expect(statements.map(\.sql) == [
                "CREATE FUNCTION f() RETURNS INT DETERMINISTIC BEGIN RETURN 1; END",
                "SELECT 2",
                "SELECT a$b$c FROM t",
                "SELECT 3",
            ])
        }
    }

    /// The mysql 8.4.13 client reads this script as the three statements.
    @Test("A quoted DELIMITER argument loses its quotes")
    func quotedDelimiterArgument() async throws {
        let script = "DELIMITER '$$'\nSELECT 1$$\ndelimiter \"//\" trailing\nSELECT 2//\nDELIMITER `;`\nSELECT 3;\n"
        for chunkSize in [1, 2, 3, 64] {
            let statements = try await Self.split(Data(script.utf8), syntax: .mysql, chunkSize: chunkSize)
            #expect(statements.map(\.sql) == ["SELECT 1", "SELECT 2", "SELECT 3"])
        }
    }

    /// The mysql 8.4.13 client reports these as errors, sends nothing for
    /// the line and keeps the previous delimiter.
    @Test("DELIMITER without a string, or with a backslash, stops with its line")
    func invalidDelimiterArguments() async throws {
        let cases: [(String, SQLStreamError)] = [
            ("SELECT 1;\nDELIMITER\nSELECT 2;\n", .delimiterWithoutString(lineNumber: 2)),
            ("SELECT 1;\nDELIMITER  \r\n", .delimiterWithoutString(lineNumber: 2)),
            ("DELIMITER ''\n", .delimiterWithoutString(lineNumber: 1)),
            ("SELECT 1;\n\nDELIMITER", .delimiterWithoutString(lineNumber: 3)),
            ("DELIMITER \\\\\n", .delimiterWithBackslash(lineNumber: 1)),
        ]
        for (script, error) in cases {
            for chunkSize in [1, 3, 64] {
                await #expect(throws: error) {
                    _ = try await Self.split(Data(script.utf8), syntax: .mysql, chunkSize: chunkSize)
                }
            }
        }
    }

    @Test("DELIMITER inside a string or after other text is data, not a command")
    func delimiterInsideStatementIsData() async throws {
        let script = "INSERT INTO t VALUES ('a\nDELIMITER ;;\n', 'DELIMITER //');\nSELECT 1 /* x */;"
        for chunkSize in [1, 3, 64] {
            let statements = try await Self.split(Data(script.utf8), syntax: .mysql, chunkSize: chunkSize)
            #expect(statements.map(\.sql) == [
                "INSERT INTO t VALUES ('a\nDELIMITER ;;\n', 'DELIMITER //')",
                "SELECT 1 /* x */",
            ])
        }
    }

    @Test("Comments before a statement are dropped, and double quotes take backslash escapes")
    func hashCommentsAndDoubleQuoteEscapes() async throws {
        let script = "# don't stop; here\nSELECT \"a\\\";b\";\nSELECT 2;"
        for chunkSize in [1, 2, 64] {
            let statements = try await Self.split(Data(script.utf8), syntax: .mysql, chunkSize: chunkSize)
            #expect(statements.map(\.sql) == [
                "SELECT \"a\\\";b\"",
                "SELECT 2",
            ])
        }
    }

    /// The mysql 8.4.13 client reads `SELECT 1--1;` as one statement whose
    /// `--1` is arithmetic, and `-- x` as a comment.
    @Test("In MySQL syntax -- opens a comment only before whitespace")
    func mysqlDoubleDashNeedsWhitespace() async throws {
        let script = "UPDATE t SET x=x--1;\nSELECT 2 -- x;\n;\nSELECT 3;--\n#--\nSELECT 4;--"
        for chunkSize in [1, 2, 3, 64] {
            let statements = try await Self.split(Data(script.utf8), syntax: .mysql, chunkSize: chunkSize)
            #expect(statements.map(\.sql) == ["UPDATE t SET x=x--1", "SELECT 2 -- x;", "SELECT 3", "SELECT 4"])
        }
    }

    /// The trigger line is what mysqldump 8.4.13 writes for a trigger whose
    /// body holds the string '*/'. The mysql 8.4.13 and mariadb 11.8.10
    /// clients read executable comments as SQL: the quote keeps the `*/`
    /// in the string, and a `;` inside one ends the statement.
    @Test("Executable comments are read as SQL, not skipped as comments")
    func executableCommentsAreSQL() async throws {
        let script = """
        DELIMITER ;;
        /*!50003 CREATE*/ /*!50017 DEFINER=`root`@`localhost`*/ /*!50003 TRIGGER `tr` BEFORE INSERT ON `t` FOR EACH ROW SET NEW.a = CONCAT(NEW.a, '*/', ';') */;;
        DELIMITER ;
        /*!50003 SELECT 'a' ; SELECT 'b' */;
        /*M!100000 SELECT "*/" */;
        /*+ hint ' */ SELECT 1;
        """
        for chunkSize in [1, 2, 3, 64] {
            let statements = try await Self.split(Data(script.utf8), syntax: .mysql, chunkSize: chunkSize)
            #expect(statements.map(\.sql) == [
                "/*!50003 CREATE*/ /*!50017 DEFINER=`root`@`localhost`*/ /*!50003 TRIGGER `tr` BEFORE INSERT ON `t` FOR EACH ROW SET NEW.a = CONCAT(NEW.a, '*/', ';') */",
                "/*!50003 SELECT 'a'",
                "SELECT 'b' */",
                "/*M!100000 SELECT \"*/\" */",
                "SELECT 1",
            ])
        }
    }

    /// mysqldump without --hex-blob writes BINARY, VARBINARY, BLOB and BIT
    /// values as raw bytes escaped only for \0 ' " \\ \n \r and \Z, so a
    /// statement need not be valid UTF-8. Bytes taken from a mysqldump 8.4.13
    /// dump of a VARBINARY value 0x00FF80C3 and a BIT(8) value b'10101010'.
    @Test("A raw binary literal that is not UTF-8 is sent as a hex literal with the same bytes")
    func rawBinaryLiteralBecomesHex() async throws {
        var script = Data("INSERT INTO `child` VALUES (1,'plain; ok',_binary '".utf8)
        script.append(contentsOf: [0x5C, 0x30, 0xFF, 0x80, 0xC3])
        script.append(Data("',_binary '".utf8))
        script.append(0xAA)
        script.append(Data("',_binary '".utf8))
        script.append(contentsOf: [0x5C, 0x5C, 0x5C, 0x27, 0x5C, 0x22, 0x5C, 0x5A, 0x5C, 0x72, 0x5C, 0x6E, 0x27, 0x27, 0x5C, 0x25, 0xFE])
        script.append(Data("','Tiếng Việt');\nSELECT 2;".utf8))
        for chunkSize in [1, 2, 3, 64] {
            let statements = try await Self.split(script, syntax: .mysql, chunkSize: chunkSize)
            #expect(statements.map(\.sql) == [
                "INSERT INTO `child` VALUES (1,'plain; ok',_binary X'00FF80C3',_binary X'AA',_binary X'5C27221A0D0A275C25FE','Tiếng Việt')",
                "SELECT 2",
            ])
        }
    }

    @Test("A raw binary literal after x--1 or inside an executable comment is rewritten too")
    func rawBinaryLiteralAfterDashesAndInExecutableComment() async throws {
        var script = Data("SELECT 1--1, _binary '".utf8)
        script.append(0xFF)
        script.append(Data("' /*!50003 , _binary '".utf8))
        script.append(0xFE)
        script.append(Data("' */;".utf8))
        let statements = try await Self.split(script, syntax: .mysql, chunkSize: 3)
        #expect(statements.map(\.sql) == ["SELECT 1--1, _binary X'FF' /*!50003 , _binary X'FE' */"])
    }

    /// Lines mysqldump 8.4.13 writes for a trigger and a routine created
    /// under NO_BACKSLASH_ESCAPES whose bodies hold 'C:\'. The mysql 8.4.13
    /// client imports this dump; a backslash read as an escape would open a
    /// string that swallows the rest of the file.
    @Test("Under NO_BACKSLASH_ESCAPES a backslash in a string is an ordinary character")
    func noBackslashEscapesFollowsSQLMode() async throws {
        let script = #"""
        /*!40101 SET @OLD_SQL_MODE=@@SQL_MODE, SQL_MODE='NO_AUTO_VALUE_ON_ZERO' */;
        INSERT INTO `t` VALUES ('x*/C:\\');
        /*!50003 SET @saved_sql_mode       = @@sql_mode */ ;
        /*!50003 SET sql_mode              = 'NO_BACKSLASH_ESCAPES' */ ;
        DELIMITER ;;
        /*!50003 CREATE*/ /*!50017 DEFINER=`root`@`localhost`*/ /*!50003 TRIGGER `tr` BEFORE INSERT ON `t` FOR EACH ROW SET NEW.a = CONCAT(NEW.a, '*/', 'C:\') */;;
        DELIMITER ;
        SELECT "C:\";
        /*!50003 SET sql_mode              = @saved_sql_mode */ ;
        SELECT 'it\'s; fine';
        SET SESSION sql_mode = 'ANSI_QUOTES,NO_BACKSLASH_ESCAPES';
        SET @m := @@session.sql_mode, sql_mode = DEFAULT;
        SELECT 'a\'b';
        SET sql_mode = @m;
        SELECT 'D:\';
        /*!40101 SET SQL_MODE=@OLD_SQL_MODE */;
        SELECT 'e\'f';
        """#
        for chunkSize in [1, 2, 3, 64] {
            let statements = try await Self.split(Data(script.utf8), syntax: .mysql, chunkSize: chunkSize)
            #expect(statements.map(\.sql) == [
                "/*!40101 SET @OLD_SQL_MODE=@@SQL_MODE, SQL_MODE='NO_AUTO_VALUE_ON_ZERO' */",
                #"INSERT INTO `t` VALUES ('x*/C:\\')"#,
                "/*!50003 SET @saved_sql_mode       = @@sql_mode */",
                "/*!50003 SET sql_mode              = 'NO_BACKSLASH_ESCAPES' */",
                #"/*!50003 CREATE*/ /*!50017 DEFINER=`root`@`localhost`*/ /*!50003 TRIGGER `tr` BEFORE INSERT ON `t` FOR EACH ROW SET NEW.a = CONCAT(NEW.a, '*/', 'C:\') */"#,
                #"SELECT "C:\""#,
                "/*!50003 SET sql_mode              = @saved_sql_mode */",
                #"SELECT 'it\'s; fine'"#,
                "SET SESSION sql_mode = 'ANSI_QUOTES,NO_BACKSLASH_ESCAPES'",
                "SET @m := @@session.sql_mode, sql_mode = DEFAULT",
                #"SELECT 'a\'b'"#,
                "SET sql_mode = @m",
                #"SELECT 'D:\'"#,
                "/*!40101 SET SQL_MODE=@OLD_SQL_MODE */",
                #"SELECT 'e\'f'"#,
            ])
        }
    }

    @Test("Comments inside a SET statement do not hide the sql_mode it sets")
    func sqlModeSetWithComments() async throws {
        let script = "SET /* keep */ sql_mode = # mode\r\n'NO_BACKSLASH_ESCAPES';\nSELECT 'C:\\'; SELECT 2;\n"
            + "SET -- back\n@@session.sql_mode = DEFAULT; SELECT 'it\\'s; x';"
        for chunkSize in [1, 3, 64] {
            let statements = try await Self.split(Data(script.utf8), syntax: .mysql, chunkSize: chunkSize)
            #expect(statements.map(\.sql).dropFirst() == [
                #"SELECT 'C:\'"#,
                "SELECT 2",
                "SET -- back\n@@session.sql_mode = DEFAULT",
                #"SELECT 'it\'s; x'"#,
            ])
        }
    }

    @Test("Under NO_BACKSLASH_ESCAPES a raw binary literal keeps its backslash")
    func rawBinaryLiteralWithoutBackslashEscapes() async throws {
        var script = Data("SET sql_mode = 'NO_BACKSLASH_ESCAPES';\nINSERT INTO t VALUES (_binary 'a\\".utf8)
        script.append(0xFF)
        script.append(Data("''');".utf8))
        let statements = try await Self.split(script, syntax: .mysql, chunkSize: 4)
        #expect(statements.last?.sql == "INSERT INTO t VALUES (_binary X'615CFF27')")
    }

    /// A dump written with --default-character-set=latin1 sets NAMES latin1,
    /// so its text values are latin1 bytes, not binary data.
    @Test("After SET NAMES with a charset other than UTF-8, a literal that is not UTF-8 fails")
    func nonUTF8LiteralUnderLatin1Names() async throws {
        var script = Data("/*!40101 SET NAMES latin1 */;\nINSERT INTO t VALUES ('caf".utf8)
        script.append(0xE9)
        script.append(Data("');\n/*!40101 SET NAMES utf8mb4 */;\nSELECT 1;".utf8))
        await #expect(throws: SQLStreamError.invalidEncoding(byteOffset: 56)) {
            _ = try await Self.split(script, syntax: .mysql, chunkSize: 5)
        }

        var utf8Names = Data("SET NAMES 'utf8mb4';\nINSERT INTO t VALUES ('".utf8)
        utf8Names.append(0xE9)
        utf8Names.append(Data("');".utf8))
        let statements = try await Self.split(utf8Names, syntax: .mysql, chunkSize: 5)
        #expect(statements.last?.sql == "INSERT INTO t VALUES (X'E9')")
    }

    @Test("Bytes that are not UTF-8 outside a string literal still fail with their offset")
    func invalidBytesOutsideLiteral() async throws {
        var script = Data("SELECT 1;\nSELECT ".utf8)
        script.append(0xFF)
        script.append(Data(";".utf8))
        for syntax in [SQLStreamReader.Syntax.standard, .postgres, .sqlite, .mysql] {
            await #expect(throws: SQLStreamError.invalidEncoding(byteOffset: 17)) {
                _ = try await Self.split(script, syntax: syntax, chunkSize: 4)
            }
        }
    }

    @Test("Syntaxes other than MySQL keep rejecting a raw binary literal")
    func otherSyntaxesRejectRawBinary() async throws {
        var script = Data("INSERT INTO t VALUES ('".utf8)
        script.append(0xFF)
        script.append(Data("');".utf8))
        for syntax in [SQLStreamReader.Syntax.standard, .postgres, .sqlite] {
            await #expect(throws: SQLStreamError.invalidEncoding(byteOffset: 23)) {
                _ = try await Self.split(script, syntax: syntax, chunkSize: 64)
            }
        }
    }

    private static func split(
        _ data: Data,
        syntax: SQLStreamReader.Syntax,
        chunkSize: Int
    ) async throws -> [SQLStreamStatement] {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("split_\(UUID().uuidString).sql")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        var statements: [SQLStreamStatement] = []
        for try await statement in SQLStreamReader.statements(from: url, syntax: syntax, chunkSize: chunkSize) {
            statements.append(statement)
        }
        return statements
    }
}
