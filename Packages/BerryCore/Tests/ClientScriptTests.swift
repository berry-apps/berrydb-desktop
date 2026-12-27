import Foundation
import Testing

@testable import BerryCore

/// What is read in a script before psql, mysql or sqlite3 is started on it.
@Suite("Scripts for command-line clients")
struct ClientScriptTests {
    private func read(_ text: String, for tool: CLIExecutable = .psql) throws -> ClientScript {
        try read(Data(text.utf8), for: tool)
    }

    private func read(_ data: Data, for tool: CLIExecutable = .psql) throws -> ClientScript {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("client-script-\(UUID().uuidString).sql")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return try ClientScript(reading: url, for: tool)
    }

    /// The text the program gets instead of `text`.
    private func rewritten(_ text: String, for tool: CLIExecutable = .psql) async throws -> String {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("client-script-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("dump.sql")
        try Data(text.utf8).write(to: url)
        let script = try ClientScript(reading: url, for: tool)
        let output = try await ProcessToolLauncher().run(ExternalToolCommand(
            executableURL: URL(fileURLWithPath: "/bin/cat"), arguments: [], environment: [:], standardInput: url,
            editedInput: .init(script: script, key: "KEY"), capturesStandardOutput: true
        ))
        #expect(output.terminationStatus == 0)
        return String(decoding: output.standardOutput, as: UTF8.self)
    }

    /// Each needs its input written and its output read while it runs, which no
    /// tool may keep the others from.
    @Test func moreToolsThanCoresRunAtOnce() async throws {
        let text = "SELECT 1;\n"
        try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<2 * ProcessInfo.processInfo.activeProcessorCount { group.addTask { try await rewritten(text) } }
            for try await output in group { #expect(output.hasSuffix(text)) }
        }
    }

    // MARK: psql

    @Test(arguments: [
        ("\\! ls", "\\!", 1),
        ("SELECT 1;\n  \\i more.sql\n", "\\i", 2),
        ("SELECT 1\n\\g out.txt\n", "\\g", 2),
        ("SELECT 1 \\gexec\n", "\\gexec", 1),
        ("SELECT 'a' \\! ls\n", "\\!", 1),
        ("COPY t FROM stdin;\n1\n\\.\n\\copy t to 'x'\n", "\\copy", 4),
        ("/* a */ \\set x `ls`\n", "\\set", 1),
        ("SELECT $a$ $b$ $a$ \\o x\n", "\\o", 1),
        ("\\connect - - other.example\n", "\\connect", 1),
        ("\\connect \"host=other.example\"\n", "\\connect", 1),
        ("\\connect -reuse-previous=on \"dbname='a' host=other.example\"\n", "\\connect", 1),
        ("\\connect shop \\! ls\n", "\\connect", 1),
        ("\\restrict a \\! ls\n", "\\restrict", 1),
        ("\\encoding SJIS\n", "\\encoding", 1), ("\\encoding :set\n", "\\encoding", 1),
        ("\\c shop other\n", "\\c", 1), ("\\c - - other.example\n", "\\c", 1), ("\\c :name\n", "\\c", 1),
        ("\\c 'host=other.example'\n", "\\c", 1), ("\\c postgresql://other.example/shop\n", "\\c", 1),
        ("\\echo `ls`\n", "\\echo", 1), ("\\echo a \\! ls\n", "\\echo", 1), ("\\echo a \\\\ SELECT 1;\n", "\\echo", 1),
        ("\\echo 'a' \\\\ SELECT 1;\n", "\\echo", 1), ("\\echo 'a\\'b' \\! ls\n", "\\echo", 1), ("\\echo it's \\! ls\n", "\\echo", 1),
        ("\\echo '`' `ls`\n", "\\echo", 1), ("\\pset format `ls`\n", "\\pset", 1),
        ("\\set ON_ERROR_STOP `ls`\n", "\\set", 1), ("\\set name 5\n", "\\set", 1), ("\\set AUTOCOMMIT off\n", "\\set", 1),
        ("\\set\n", "\\set", 1), ("\\echoes x\n", "\\echoes", 1), ("\\o out.txt\n", "\\o", 1),
    ])
    func aCommandOfPsqlIsRefusedWithItsLine(text: String, command: String, line: Int) {
        #expect(throws: ExternalToolError.clientCommand(command, of: .psql, line: line)) { try read(text) }
    }

    /// The whole file is read, further than the count for the question goes.
    @Test func aCommandBehindTheFirstMegabytesIsFound() {
        let row = String(repeating: "some text ", count: 1_000) + "\n"
        let rows = SQLScriptPrescan.defaultByteLimit / row.utf8.count + 10
        let text = "COPY t (a) FROM stdin;\n" + String(repeating: row, count: rows) + "\\.\nSELECT 1 \\! ls\n"
        #expect(throws: ExternalToolError.clientCommand("\\!", of: .psql, line: rows + 3)) { try read(text) }
    }

    @Test(arguments: [
        #"SELECT 'a\!b', "c\!", $$ \! $$, E'\'\!';"#,
        "-- \\! ls\n/* \\! /* nested */ \\! */ SELECT 1;\n",
        "COPY t (a) FROM stdin;\n\\N\n\\! x\n\\\\! y\n\\.\nSELECT 1;\n",
        "SELECT 1\\; SELECT 2;\n",
        "CREATE FUNCTION f() RETURNS int LANGUAGE sql AS $_$ SELECT '\\d'::int; $_$;\n",
    ])
    func whatOnlyLooksLikeACommandIsLeftAlone(text: String) throws {
        #expect(try read(text).edits.isEmpty)
    }

    /// Text in another character set is converted by the program.
    @Test(arguments: [CLIExecutable.psql, .mysql, .sqlite3])
    func textOutsideUTF8IsNoReasonToRefuse(tool: CLIExecutable) throws {
        let latin1 = Data("INSERT INTO t VALUES ('caf".utf8) + [0xE9] + Data("');\n".utf8)
        #expect(try read(latin1, for: tool).edits.isEmpty)
    }

    /// `pg_dump --create` of version 19.0. The number of lines stays the same,
    /// so that psql names the lines of the file.
    @Test func aDumpThatChoosesItsDatabaseGetsTheKeyOfTheRun() async throws {
        let dump = """
            \\restrict abc

            CREATE DATABASE shop;

            \\unrestrict abc
            \\connect shop
            \\restrict abc

            COPY t (a) FROM stdin;
            \\\\connect x
            \\.

            \\unrestrict abc

            """
        let expected = """


            CREATE DATABASE shop;

            \\unrestrict KEY
            \\connect shop
            \\restrict KEY

            COPY t (a) FROM stdin;
            \\\\connect x
            \\.



            """
        #expect(try await rewritten(dump) == expected)
    }

    /// What people write at the start of a file and between its statements.
    @Test(arguments: [
        "\\set ON_ERROR_STOP on", "\\set ON_ERROR_STOP 1", "\\set QUIET on", "\\echo Loading: users (it's 1 of 2)", "\\echo",
        "\\echo 10:30 :HOME :'name'", "\\echo '\\n=== \"Users\" ===\\n'", "\\echo \"a\\b `c`\"",
        "\\qecho done", "\\timing", "\\timing on", "\\pset pager off", "\\x on", "\\t",
    ])
    func aLineThatOnlyChangesTheOutputIsLeftOut(line: String) async throws {
        #expect(try await rewritten("\(line)\nSELECT 1;\n  \(line)\r\nSELECT 2;\n") == "\nSELECT 1;\n  \nSELECT 2;\n")
        #expect(try await rewritten("SELECT 1 \(line)\n, 2;\n") == "SELECT 1 \n, 2;\n")
        #expect(try await rewritten("\(line)\n\\c shop\nSELECT 1;\n") == "\\unrestrict KEY\n\\c shop\n\\restrict KEY\nSELECT 1;\n")
    }

    /// Dumps of versions without the restricted mode, the form for a name
    /// with other characters than letters and digits, and those that people
    /// write.
    @Test(arguments: [
        "\\connect shop", "\\connect \"My-Shop\"", "\\encoding SQL_ASCII",
        "\\connect -reuse-previous=on \"dbname='my shop\\'s'\"", "\\c shop", "\\c shop;", "\\c \"My-Shop\"",
        "\\encoding UTF8", "\\encoding 'utf-8'", "\\encoding LATIN1", "\\encoding win1252",
    ])
    func theFormsOfPgDumpAreKept(command: String) async throws {
        let text = try await rewritten("SET a = 1;\n\(command)\r\nSELECT 1;\n")
        #expect(text == "SET a = 1;\n\\unrestrict KEY\n\(command)\n\\restrict KEY\nSELECT 1;\n")
    }

    /// The file is read in parts, and a command can lie across two of them.
    @Test(arguments: [65_520, 65_530, 65_535, 65_536, 65_537])
    func aCommandAcrossTwoPartsIsReplacedWhole(length: Int) async throws {
        let comment = "--" + String(repeating: "x", count: length - 3) + "\n"
        let text = try await rewritten(comment + "\\connect shop\nSELECT 1;\n")
        #expect(text == comment + "\\unrestrict KEY\n\\connect shop\n\\restrict KEY\nSELECT 1;\n")
    }

    @Test func aChangeBehindALinkIsNoticed() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("client-script-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("dump.sql"), link = directory.appendingPathComponent("link.sql")
        try Data("SELECT 1;\n".utf8).write(to: file)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        let script = try ClientScript(reading: link, for: .psql)
        #expect(script.isUnchanged)
        try Data("SELECT 1;\nSELECT 2;\n".utf8).write(to: file)
        #expect(!script.isUnchanged)
    }

    /// More than a pipe holds, to a program that ends without reading it.
    @Test func aProgramThatEndsEarlyDoesNotHoldTheRun() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("client-script-\(UUID().uuidString).sql")
        try Data(("\\connect shop\n" + String(repeating: "SELECT 1;\n", count: 100_000)).utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let command = ExternalToolCommand(
            executableURL: URL(fileURLWithPath: "/usr/bin/false"), arguments: [], environment: [:], standardInput: url,
            editedInput: .init(script: try ClientScript(reading: url, for: .psql), key: "KEY"), capturesStandardOutput: false
        )
        #expect(try await ProcessToolLauncher().run(command).terminationStatus != 0)
    }

    /// Further than the estimate for the question reads.
    @Test func whatEveryLevelAsksAboutIsFoundInTheWholeFile() throws {
        let rows = "COPY t (a) FROM stdin;\n" + String(repeating: "some text\n", count: SQLScriptPrescan.defaultByteLimit / 10 + 10) + "\\.\n"
        #expect(try read(rows + "DROP TABLE t;\nDELETE FROM u;\n").alwaysAsked.isEmpty)
        #expect(try read(rows + "DROP ROLE ann;\n").alwaysAsked == [.accountDrop])
        #expect(try read(rows + "SELECT pg_terminate_backend(5);\n").alwaysAsked == [.sessionControl])
        #expect(try read("INSERT INTO t VALUES ('DROP USER ann');\nDROP USER ann;\n", for: .mysql).alwaysAsked == [.accountDrop])
        #expect(try read("DROP TABLE t;\n", for: .sqlite3).alwaysAsked.isEmpty)
    }

    /// The end of the rows is found wherever the parts of the file are cut,
    /// also right behind a row longer than a part.
    @Test(arguments: [0, 1, 2, 3, 4, 5, 6, 65_536, 200_000])
    func theEndOfTheRowsIsFoundInEveryPart(length: Int) {
        let start = "COPY t (a) FROM stdin;\n"
        let row = String(repeating: "x", count: 65_536 - start.utf8.count + length)
        for end in ["\\.\n", "\\.\r\n"] {
            let text = start + row + "\n" + end + "\\! ls\n"
            #expect(throws: ExternalToolError.clientCommand("\\!", of: .psql, line: 4)) { try read(text) }
        }
        // The same two characters at the end of a row are part of it.
        #expect(throws: Never.self) { try read(start + row + "\\.\n\\! x\n\\.\n") }
    }

    /// A row is held no longer than it takes to see that it is not the end,
    /// and a long line of a command is searched once.
    @Test func aLongLineIsReadOnce() throws {
        var splitter = SQLScriptSplitter(syntax: .postgres, findsClientCommands: true)
        var found: [SQLStreamStatement] = []
        let part = Data(repeating: UInt8(ascii: "x"), count: 1_000)
        try splitter.feed(Data("COPY t (a) FROM stdin;\n".utf8), into: &found)
        for _ in 0..<100 {
            try splitter.feed(part, into: &found)
            #expect(splitter.heldBytes <= 3)
        }
        try splitter.feed(Data("\n\\.\n\\echo ".utf8), into: &found)
        for _ in 0..<100 { try splitter.feed(part, into: &found) }
        #expect(found.count == 1)
        try splitter.feed(Data("\n".utf8), into: &found)
        #expect(found.last?.sql.utf8.count == 100_006 && found.last?.lineNumber == 4)
    }

    // MARK: mysql and sqlite3

    @Test(arguments: [
        ("SELECT 1;\n\\! ls\n", "\\!", 2), ("SELECT 1 \\T x\n;", "\\T", 1), ("source x.sql\n", "source", 1),
        ("SELECT 1;\nSYSTEM ls\n", "SYSTEM", 2), ("# a\ntee x\n", "tee", 2),
    ])
    func aCommandOfMysqlIsRefused(text: String, command: String, line: Int) {
        #expect(throws: ExternalToolError.clientCommand(command, of: .mysql, line: line)) { try read(text, for: .mysql) }
    }

    /// mysql would send both lines as one statement.
    @Test(arguments: [
        "SELECT 1;\nUSE shop\nCREATE TABLE t (a int);\n", "SELECT 1;\nuse `my shop` # the shop\r\n\r\nSELECT 2;\n",
        "-- a\nUse shop -- b\nSELECT 1;\n", "\nUSE shop\n-- the tables\nCREATE TABLE t (a int);\n",
    ])
    func aUseWithoutItsDelimiterIsNamed(text: String) {
        #expect(throws: ExternalToolError.unendedUse(line: 2)) { try read(text, for: .mysql) }
    }

    @Test(arguments: [
        "DELIMITER //\nUSE shop;\nCREATE PROCEDURE a() BEGIN SELECT 1; END//\n", "USE shop\n-- a\n/* b */ # c\n;\nSELECT 1;\n",
        "USE shop\n;\nUSE `shop`;\nSELECT 1;\n", "USE shop; -- a\nSELECT 1;\n", "SELECT 1;\nUSE shop\n",
        "/*M!999999\\- enable the sandbox mode */ \nSELECT 1;\n",
        "DELIMITER ;;\nCREATE TRIGGER a BEFORE INSERT ON t FOR EACH ROW BEGIN SET @a = '\\!'; END ;;\nDELIMITER ;\n",
        "DELIMITER ;;\nSELECT '\\G' ;;\nDELIMITER ;\nSELECT `\\G`; -- \\G\n",
        "USE shop;\nINSERT INTO t VALUES (\\N, 'it\\'s \\! x');\nSELECT source FROM t;\n",
    ])
    func aDumpOfMysqlIsAccepted(text: String) throws {
        #expect(try read(text, for: .mysql).edits.isEmpty)
    }

    /// It ends a statement like the delimiter does, for a layout of the rows
    /// that nobody reads.
    @Test func anEndOfMysqlWithALayoutIsReplacedByTheDelimiter() async throws {
        let text = "SELECT 'a\\G'\\G\nSELECT 1 \\g SELECT 2;\nDELIMITER //\nSELECT 3; SELECT 4\\G\nDELIMITER ;\nSELECT 5\\G"
        let expected = "SELECT 'a\\G';\nSELECT 1 ; SELECT 2;\nDELIMITER //\nSELECT 3; SELECT 4//\nDELIMITER ;\nSELECT 5;"
        #expect(try await rewritten(text, for: .mysql) == expected)
        #expect(try await rewritten("USE shop\\G\nSELECT 1;\n", for: .mysql) == "USE shop;\nSELECT 1;\n")
        #expect(throws: ExternalToolError.clientCommand("\\!", of: .mysql, line: 2)) { try read("SELECT 1\\G\n\\! ls\n", for: .mysql) }
    }

    @Test(arguments: [
        ("SELECT 1;\n.shell ls\n", ".shell", 2), (".print a\n.read x.sql\n", ".read", 2),
        ("-- a\n.import x t\n", ".import", 2), ("# it's\n.shell ls\n", ".shell", 2), (".print it's\n.system ls\n", ".system", 2),
    ])
    func aCommandOfSqlite3IsRefused(text: String, command: String, line: Int) {
        #expect(throws: ExternalToolError.clientCommand(command, of: .sqlite3, line: line)) { try read(text, for: .sqlite3) }
    }

    /// The program stops at these in its safe mode.
    @Test(arguments: [
        ("CREATE TABLE t(a);\nVACUUM;\n", "VACUUM", 2), ("-- a\n/* b */ vacuum main INTO 'x.db';\n", "VACUUM", 2),
        ("SELECT 1; Attach DATABASE ':memory:' AS b;\n", "ATTACH", 1),
    ])
    func aStatementThatSqlite3DoesNotRunIsNamed(text: String, statement: String, line: Int) {
        #expect(throws: ExternalToolError.clientStatement(statement, of: .sqlite3, line: line)) { try read(text, for: .sqlite3) }
    }

    @Test(arguments: [
        "SELECT vacuum FROM t;\nINSERT INTO t VALUES ('\nATTACH x');\n",
        "PRAGMA foreign_keys=OFF;\nBEGIN TRANSACTION;\nCREATE TABLE t(a);\nINSERT INTO t VALUES('\n.shell ls');\nCOMMIT;\n",
        ".headers on\n.print done\nSELECT .5;\n", ".header on\n.timeout 500\nSELECT 1;\n", "# it's the shop\nCREATE TABLE t(a);\n# \"b\nINSERT INTO t VALUES (1);\n",
        "CREATE TRIGGER a AFTER INSERT ON t BEGIN\nSELECT 1;\nSELECT 2;\nEND;\n",
    ])
    func aDumpOfSqlite3IsAccepted(text: String) throws {
        #expect(try read(text, for: .sqlite3).edits.isEmpty)
    }
}
