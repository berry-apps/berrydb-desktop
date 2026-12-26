import Foundation
import Testing

@testable import BerryCore

/// Reads `script` in chunks of every size that can cut a token differently
/// and returns the statements, which must be the same for each.
func readScript(_ script: String, syntax: SQLStreamReader.Syntax) async throws -> [SQLStreamStatement] {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("script-\(UUID().uuidString).sql")
    try Data(script.utf8).write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    var results: [Result<[SQLStreamStatement], SQLStreamError>] = []
    for chunkSize in [1, 2, 3, 7, 65536] {
        var statements: [SQLStreamStatement] = []
        do {
            for try await statement in SQLStreamReader.statements(from: url, syntax: syntax, chunkSize: chunkSize) {
                statements.append(statement)
            }
            results.append(.success(statements))
        } catch let error as SQLStreamError {
            results.append(.failure(error))
        }
    }
    for result in results.dropFirst() { #expect(result == results[0]) }
    return try results[0].get()
}

@Suite("SQL Server scripts")
struct SQLStreamReaderSQLServerTests {
    private func read(_ script: String) async throws -> [String] {
        try await readScript(script, syntax: .sqlserver).map(\.sql)
    }

    @Test func goEndsBatch() async throws {
        let batch = "DECLARE @a int = 1;\nSELECT @a;"
        #expect(try await read("\(batch)\nGO\n\(batch)\r\n  go  -- next; one\r\nSELECT 2\nGo 1\n\nGO\nGO") == [batch, batch, "SELECT 2"])
        #expect(try await read("GO\nSELECT 1\nGO") == ["SELECT 1"])
        // Part of a name, or of a statement.
        #expect(try await read("SELECT 1 AS\ngoing, 2 AS x\nGO") == ["SELECT 1 AS\ngoing, 2 AS x"])
        #expect(try await read("SELECT 1 AS a GO\nGO") == ["SELECT 1 AS a GO"])
        let insert = "INSERT INTO t VALUES (1)", procedure = "CREATE PROC p AS SELECT 1; SELECT 2;"
        #expect(try await read("\(insert)\nGO 3\n\(procedure)\nGO 2") == [insert, insert, insert, procedure, procedure])
        await #expect(throws: SQLStreamError.batchCount("10001", lineNumber: 2)) { try await read("\(insert)\nGO 10001\n") }
        let script = String(repeating: "\(insert);\n", count: 101)
        await #expect(throws: SQLStreamError.batchCount("10000", lineNumber: 104)) {
            try await read("SELECT 1\nGO\n\(script)GO 10000\n")
        }
    }

    /// `GO` is a valid alias, so a line that is not taken for a separator
    /// would put the next batch into the procedure without an error.
    @Test func aCommentCanFollowGo() async throws {
        let procedure = "CREATE PROCEDURE p AS SELECT 1"
        for line in ["GO /* next; one */", "go/**/", "GO 1 /* a */ /* b */ -- c", "GO\t--c"] {
            #expect(try await read("\(procedure)\n\(line)\nDELETE FROM a\nGO") == [procedure, "DELETE FROM a"], "\(line)")
        }
        for line in ["GO;", "GO ;", "GO /* a", "GO /* a */ SELECT 2", "GO 1;"] {
            await #expect(throws: SQLStreamError.batchSeparatorLine(lineNumber: 2), "\(line)") {
                try await read("\(procedure)\n\(line)\nDELETE FROM a\nGO")
            }
        }
        #expect(try await read("SELECT 4\ngo / 2 AS x") == ["SELECT 4\ngo / 2 AS x"])
    }

    @Test func goInsideStringIsNotSeparator() async throws {
        let batches = [
            "DECLARE @a nvarchar(9) = N'\nGO\n'; SELECT @a",
            "DECLARE @b int /* a /* b */\nGO\n*/ = 1; SELECT @b",
            "DECLARE @c int; SELECT 1 AS [x]]\nGO\n], 2 AS \"\nGO\n\"",
        ]
        #expect(try await read(batches.joined(separator: "\nGO\n") + "\nGO\n") == batches)
    }

    @Test func createProcedureBodyKeepsInnerSemicolons() async throws {
        for definition in [
            "-- first; line\nCREATE PROCEDURE p AS\nDELETE FROM a;\nDELETE FROM b;",
            "create or alter proc dbo.p as delete from a; delete from b",
            "CREATE TRIGGER t ON a AFTER INSERT AS BEGIN DELETE FROM b; DELETE FROM c; END",
            "ALTER FUNCTION f () RETURNS int AS BEGIN DECLARE @a int; RETURN 1; END;",
            "CREATE VIEW v AS SELECT 1 AS a;",
        ] {
            #expect(try await read("SELECT 1;\nGO\n\(definition)\nGO\nDELETE FROM d;") == ["SELECT 1", definition, "DELETE FROM d"])
        }
    }

    @Test func sqlServerBackslashIsLiteral() async throws {
        #expect(try await read(#"INSERT INTO t VALUES (N'C:\'); DELETE FROM t WHERE a = 'x\';"#)
            == [#"INSERT INTO t VALUES (N'C:\')"#, #"DELETE FROM t WHERE a = 'x\'"#])
        #expect(try await read("INSERT INTO t VALUES ($1); SELECT $a$, 1; SELECT 2")
            == ["INSERT INTO t VALUES ($1)", "SELECT $a$, 1", "SELECT 2"])
    }

    /// The server would run what is left of a statement that a `;` cuts, so
    /// only statements that are known to be independent are sent alone.
    @Test func onlyIndependentStatementsAreSentAlone() async throws {
        let whole = [
            "IF 1 = 0\nBEGIN\n  DELETE FROM a;\n  DELETE FROM b;\nEND",
            "DECLARE @n int = 0; WHILE @n < 2 BEGIN SET @n += 1; DELETE FROM a; END",
            "INSERT INTO a VALUES (1); SELECT SCOPE_IDENTITY();",
            "BEGIN TRY DELETE FROM a; END TRY BEGIN CATCH THROW; END CATCH",
            "RETURN; DELETE FROM a",
            "dbo.fill; DELETE FROM a",
            "[dbo].[fill]; DELETE FROM a",
            "SET NOCOUNT ON IF 1 = 0 BEGIN DELETE FROM a; DELETE FROM b; END",
            "BEGIN; DELETE FROM a; END",
            "RAISERROR('no', 16, 1); DELETE FROM a",
        ]
        for batch in whole { #expect(try await read(batch) == [batch]) }

        let statements = try await readScript("""
            -- one
            DROP TABLE IF EXISTS a; ;CREATE TABLE a (id int);

            /* two */ BEGIN TRAN; MERGE a USING b ON a.id = b.id WHEN MATCHED THEN DELETE; COMMIT;
            -- the end;
            """, syntax: .sqlserver)
        #expect(statements.map(\.sql) == [
            "-- one\nDROP TABLE IF EXISTS a", "CREATE TABLE a (id int)", "/* two */ BEGIN TRAN",
            "MERGE a USING b ON a.id = b.id WHEN MATCHED THEN DELETE;", "COMMIT",
        ])
        #expect(statements.map(\.lineNumber) == [2, 2, 4, 4, 4])
    }

    /// A file without any GO is one batch, and rows must not pile up.
    @Test func aLongBatchIsNotHeld() throws {
        let row = "INSERT INTO t VALUES (N'\(String(repeating: "x", count: 1000))');\n"
        var splitter = SQLScriptSplitter(syntax: .sqlserver)
        var read: [SQLStreamStatement] = []
        for _ in 0..<1000 { try splitter.feed(Data(row.utf8), into: &read) }
        #expect(read.isEmpty)
        for _ in 0..<1000 { try splitter.feed(Data(row.utf8), into: &read) }
        #expect(read.count > 1900)
        #expect(read.last?.lineNumber == read.count)
        // What comes later can still be a batch of its own.
        var later = splitter
        try later.feed(Data("DECLARE @a int = 1; DELETE FROM t WHERE a = @a;".utf8), into: &read)
        try later.finish(into: &read)
        #expect(read.last?.sql == "DECLARE @a int = 1; DELETE FROM t WHERE a = @a;")
        #expect(read.count == 2001)
        for refused in ["SELECT SCOPE_IDENTITY()", "CREATE PROCEDURE p AS DELETE FROM a; DELETE FROM b;"] {
            var refusing = splitter, none: [SQLStreamStatement] = []
            #expect(throws: SQLStreamError.batchTooLong(lineNumber: 2001)) {
                try refusing.feed(Data(refused.utf8), into: &none)
                try refusing.finish(into: &none)
            }
            #expect(none.isEmpty)
        }
    }

    @Test func aByteOrderMarkIsSkipped() async throws {
        for syntax in [SQLStreamReader.Syntax.sqlserver, .postgres, .mysql, .sqlite] {
            let statements = try await readScript("\u{FEFF}SELECT 1;SELECT 2", syntax: syntax)
            #expect(statements == [.init(sql: "SELECT 1", lineNumber: 1, byteOffset: 3), .init(sql: "SELECT 2", lineNumber: 1, byteOffset: 12)])
        }
    }
}

/// A body whose end the reader cannot see, and a file that ends too early,
/// stop the run. Each statement inside such a body is valid on its own.
@Suite("Scripts that cannot be split safely")
struct UnmarkedBodyTests {
    @Test(arguments: [
        "CREATE TRIGGER t AFTER INSERT ON a FOR EACH ROW BEGIN SET @x = 1; DELETE FROM b; END",
        "CREATE DEFINER=`root`@`%` PROCEDURE p () BEGIN DELETE FROM b; END",
        "CREATE DEFINER = begin@localhost PROCEDURE p () BEGIN DELETE FROM b; END",
        "/*!50003 CREATE*/ /*!50017 DEFINER=`a`@`b`*/ /*!50003 TRIGGER t BEFORE INSERT ON a FOR EACH ROW BEGIN SET @x = 1; DELETE FROM b; END */",
        "CREATE PROCEDURE p () IF 1 THEN SELECT 1; DELETE FROM b; END IF",
        "CREATE PROCEDURE p () l: LOOP DELETE FROM b; LEAVE l; END LOOP",
        "CREATE PROCEDURE p () REPEAT DELETE FROM b; UNTIL 1 END REPEAT",
        "CREATE PROCEDURE p () CASE 1 WHEN 1 THEN DELETE FROM b; END CASE",
        "CREATE EVENT e ON SCHEDULE EVERY 1 DAY DO BEGIN DELETE FROM b; END",
        "BEGIN NOT ATOMIC DELETE FROM b; END",
        "CREATE PROCEDURE p () IF 1 > 0. THEN DELETE FROM b; END IF",
        "CREATE PROCEDURE app.p () BEGIN DELETE FROM b; END",
        "CREATE PROCEDURE p () IF EXISTS (SELECT b.* FROM b WHERE 1 IN (SELECT b.*)) THEN DELETE FROM b; END IF",
        "CREATE TRIGGER app.`t` AFTER INSERT ON app.`a` FOR EACH ROW BEGIN DELETE FROM b; END",
        "IF 1 THEN DELETE FROM b; END IF",
        "FOR i IN 1..2 DO DELETE FROM b; END FOR",
    ])
    func mysqlBodyWithoutDelimiterIsRefused(statement: String) async throws {
        await #expect(throws: SQLStreamError.unmarkedBody(lineNumber: 1)) { try await readScript(statement + ";", syntax: .mysql) }
        let marked = "DELIMITER ;;\n\(statement);;\nDELIMITER ;\nSELECT 1;"
        #expect(try await readScript(marked, syntax: .mysql).map(\.sql) == [statement, "SELECT 1"])
    }

    @Test(arguments: [
        "CREATE TRIGGER t BEFORE INSERT ON a FOR EACH ROW SET NEW.b = IF(NEW.b IS NULL, 1, REPEAT('x', 2))",
        "CREATE FUNCTION f () RETURNS INT DETERMINISTIC RETURN CASE WHEN 1 THEN 1 ELSE 2 END",
        "CREATE EVENT e ON SCHEDULE EVERY 1 DAY DO DELETE FROM b",
        "CREATE PROCEDURE p () DELETE FROM b",
        "CREATE PROCEDURE p (begin INT) DELETE FROM b WHERE a = (SELECT CASE WHEN 1 THEN 2 END)",
        "CREATE TABLE begin_loop (`begin` INT, b INT) -- trigger begin",
        "CREATE OR REPLACE VIEW v AS SELECT 'begin' AS `trigger`",
        "BEGIN", "BEGIN WORK", "START TRANSACTION", "REPLACE INTO a VALUES (1)", "DO SLEEP(0)",
        "INSERT INTO a SELECT CASE WHEN 1 THEN 2 END",
    ])
    func mysqlSingleStatementsNeedNoDelimiter(statement: String) async throws {
        #expect(try await readScript("\(statement)\n;\nSELECT 1", syntax: .mysql).map(\.sql).last == "SELECT 1")
        #expect(try await readScript("\(statement)\n;\nSELECT 1", syntax: .mysql).count == 2)
    }

    @Test func postgresBodiesOfOtherEnginesAreRefused() async throws {
        for statement in [
            "CREATE TRIGGER t AFTER INSERT ON a BEGIN DELETE FROM b; DELETE FROM c; END",
            "CREATE TRIGGER t AFTER INSERT ON a FOR EACH ROW DELETE FROM b",
        ] {
            await #expect(throws: SQLStreamError.unmarkedBody(lineNumber: 1)) {
                try await readScript(statement + ";", syntax: .postgres)
            }
        }
        let own = [
            "CREATE FUNCTION f(begin date, repeat integer) RETURNS int LANGUAGE sql AS 'SELECT 1'",
            "CREATE TRIGGER t AFTER INSERT ON a FOR EACH ROW EXECUTE FUNCTION f()",
            "CREATE CONSTRAINT TRIGGER t AFTER INSERT ON a FOR EACH ROW EXECUTE PROCEDURE f()",
            "CREATE FUNCTION f() RETURNS int BEGIN ATOMIC SELECT 1; SELECT 2; END",
            "CREATE FUNCTION f() RETURNS trigger LANGUAGE plpgsql AS 'BEGIN DELETE FROM b; RETURN NEW; END'",
            "CREATE TRIGGER t BEFORE UPDATE ON a FOR EACH ROW WHEN (OLD.* IS DISTINCT FROM NEW.*) EXECUTE FUNCTION f()",
            // Names that are words of a body in MySQL.
            "CREATE FUNCTION app.loop() RETURNS int LANGUAGE sql AS 'SELECT 1'",
            "CREATE OR REPLACE PROCEDURE app . while() LANGUAGE sql AS 'SELECT 1'",
            "CREATE UNLOGGED TABLE event (id int)",
            "CREATE UNLOGGED TABLE public.trigger (id int)",
            "CREATE FOREIGN TABLE event (id int) SERVER s",
            // Its actions stand in parentheses, each a statement of its own.
            "CREATE RULE r AS ON DELETE TO a DO ALSO (DELETE FROM b; DELETE FROM c)",
        ]
        #expect(try await readScript(own.joined(separator: ";\n") + ";", syntax: .postgres).map(\.sql) == own)
    }

    @Test func sqliteRoutinesOfOtherEnginesAreRefused() async throws {
        let trigger = "CREATE TRIGGER t AFTER INSERT ON a BEGIN DELETE FROM b; DELETE FROM c; END"
        #expect(try await readScript("BEGIN;\n\(trigger);\nCOMMIT;", syntax: .sqlite).map(\.sql) == ["BEGIN", trigger, "COMMIT"])
        #expect(try await readScript(trigger, syntax: .sqlite).map(\.sql) == [trigger])
        await #expect(throws: SQLStreamError.unmarkedBody(lineNumber: 1)) {
            try await readScript("CREATE PROCEDURE p () BEGIN DELETE FROM b; DELETE FROM c; END;", syntax: .sqlite)
        }
    }

    @Test(arguments: [
        ("INSERT INTO a VALUES ('x", [SQLStreamReader.Syntax.sqlserver, .mysql, .postgres, .sqlite]),
        ("SELECT 1 /* x", [.sqlserver, .postgres, .sqlite]),
        ("SELECT 1 AS [x", [.sqlserver, .sqlite]),
        ("CREATE FUNCTION f() RETURNS int AS $$ SELECT 1; ", [.postgres]),
        ("CREATE FUNCTION f() RETURNS int BEGIN ATOMIC SELECT 1; ", [.postgres]),
        ("INSERT INTO a VALUES (1", [.postgres]),
        ("CREATE TRIGGER t AFTER INSERT ON a BEGIN DELETE FROM b;", [.sqlite]),
    ])
    func aFileCutOffInAStatementStops(tail: String, syntaxes: [SQLStreamReader.Syntax]) async throws {
        for syntax in syntaxes {
            await #expect(throws: SQLStreamError.unfinishedStatement(lineNumber: 2)) {
                try await readScript("SELECT 1;\n" + tail, syntax: syntax)
            }
        }
    }

    @Test func aFileCanEndWithoutATerminator() async throws {
        for syntax in [SQLStreamReader.Syntax.sqlserver, .mysql, .postgres, .sqlite] {
            #expect(try await readScript("SELECT 1;\nSELECT 2 -- it's", syntax: syntax).count == 2)
        }
    }
}
