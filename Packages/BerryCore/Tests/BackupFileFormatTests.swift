import BerryDriverKit
import Foundation
import Testing

@testable import BerryCore

@Suite("Statements of a backup")
struct BackupWriterTests {
    private func text(_ entry: SchemaDump.Entry, _ driver: DriverID) -> String? {
        BackupStatementText(driver: driver, opening: []).text(of: entry)
    }

    @Test func mysqlRoutineWrappedInDelimiter() throws {
        let body = "CREATE PROCEDURE p () BEGIN DELETE FROM a; DELETE FROM b; END"
        #expect(text(.init(kind: "PROCEDURE", name: "p", statements: ["SET @m = @@sql_mode", body]), .mysql) == """

            -- PROCEDURE: p
            DELIMITER ;;
            SET @m = @@sql_mode
            ;;
            \(body)
            ;;
            DELIMITER ;

            """)
        // The delimiter is one that the body does not hold.
        let doubled = "CREATE PROCEDURE p () BEGIN SELECT ';;'; DELETE FROM b;; END -- $$1$$"
        let written = try #require(text(.init(kind: "PROCEDURE", name: "p", statements: [doubled]), .mysql))
        #expect(written.contains("DELIMITER $$2$$\n\(doubled)\n$$2$$\nDELIMITER ;\n"))
        #expect(text(.init(kind: "TABLE", name: "t", statements: ["CREATE TABLE t (id int)"]), .mysql) == "\n-- TABLE: t\nCREATE TABLE t (id int);\n")
    }

    @Test func sqlServerStatementsEndWithGo() {
        let module = "-- note\nCREATE PROCEDURE p AS DELETE FROM a; DELETE FROM b"
        #expect(text(.init(kind: "PROCEDURE", name: "p", statements: ["SET ANSI_NULLS ON", module]), .sqlserver)
            == "\n-- PROCEDURE: p\nSET ANSI_NULLS ON\nGO\n\(module)\nGO\n")
    }

    /// One that the reader would take for something else is not written.
    @Test func whatDoesNotReadBackIsLeftOut() {
        #expect(text(.init(kind: "PROCEDURE", name: "p", statements: ["CREATE PROCEDURE p AS SELECT 1\nGO\nDELETE FROM a"]), .sqlserver) == nil)
        #expect(text(.init(kind: "VIEW", name: "v", statements: ["CREATE VIEW v AS SELECT 'x"]), .mysql) == nil)
        #expect(text(.init(kind: "TRIGGER", name: "t", statements: ["CREATE TRIGGER t AFTER INSERT ON a BEGIN DELETE FROM b; END"]), .sqlite) != nil)
    }
}

@Suite("Header of a backup")
struct BackupHeaderTests {
    private func check(_ text: String, for driver: DriverID) throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("header-\(UUID().uuidString).sql")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(text.utf8).write(to: url)
        try BackupFileHeader.check(url, for: driver)
    }

    @Test func recordsConsistencyMode() {
        let header = BackupFileHeader.Format2(engine: .sqlserver, server: "16.0; x\n1", consistency: .none)
        #expect(header.line == "-- BerryDB backup; format=2; engine=sqlserver; server=16.0  x 1; consistency=none; checksum=sha256\n")
        #expect(BackupFileHeader(firstLine: header.line.dropLast()) == .format2(.init(engine: .sqlserver, server: "16.0  x 1", consistency: .none)))
    }

    @Test func otherFilesHaveNoHeader() {
        #expect(BackupFileHeader(firstLine: "-- BerryDB backup — my; format=2; server") == .format1)
        #expect(BackupFileHeader(firstLine: "-- MySQL dump 10.13") == nil)
        for line in ["-- BerryDB backup; format=3; engine=mysql", "-- BerryDB backup; format=2; engine=db2", "-- BerryDB backup;"] {
            #expect(BackupFileHeader(firstLine: line) == .unknownFormat)
        }
    }

    private func lacksTimeZone(_ text: String, for driver: DriverID = .mysql, isStopped: () -> Bool = { false }) throws -> Bool {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("berry-zone-\(UUID().uuidString).sql")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(text.utf8).write(to: file)
        return try BackupFileHeader.lacksTimeZone(file, for: driver, isStopped: isStopped)
    }

    /// The versions up to 1.3.0 wrote the values of TIMESTAMP columns in the
    /// time zone of the server and did not name it.
    @Test(arguments: [
        ("-- BerryDB backup; format=2; engine=mysql; server=8.4.13; consistency=none", "`at` timestamp(3) NULL", true),
        ("-- BerryDB backup — shop", "`a``b` timestamp NOT NULL DEFAULT CURRENT_TIMESTAMP", true),
        ("-- BerryDB backup — shop", "`at` datetime NULL", false), ("-- BerryDB backup — shop", "`timestamp` int NULL", false),
        ("-- BerryDB backup; format=2; engine=mysql; server=9; consistency=none\nSET SESSION time_zone = '+00:00';", "`at` timestamp NULL", false),
        ("-- MySQL dump 10.13", "`at` timestamp NULL", false),
    ])
    func timesOfAnUnnamedZoneAreFound(header: String, column: String, expected: Bool) throws {
        let table = header + "\n\n-- TABLE: t\nCREATE TABLE `t` (\n  `id` int NOT NULL,\n  \(column)\n) ENGINE=InnoDB;\n"
        let whole = table + "\n-- Data: t\nINSERT INTO `t` VALUES\n  (1, NULL);\n"
        #expect(try lacksTimeZone(whole) == expected)
        #expect(try !lacksTimeZone(whole, for: .postgres))
        // Without rows and without a time as a default nothing is shifted.
        #expect(try !lacksTimeZone(table))
    }

    /// A file with the structure only has times, too.
    @Test(arguments: [
        ("`at` timestamp NOT NULL DEFAULT '2020-07-01 10:00:00'", true), ("`at` timestamp NULL DEFAULT '0000-00-00 00:00:00'", false),
        ("`at` timestamp NULL DEFAULT CURRENT_TIMESTAMP COMMENT 'is DEFAULT ''2020'''", false),
        ("`at` datetime DEFAULT '2020-07-01 10:00:00'", false),
    ])
    func aDefaultOfAnUnnamedZoneIsFound(column: String, expected: Bool) throws {
        let table = "\n-- TABLE: t\nCREATE TABLE `t` (\n  \(column)\n) ENGINE=InnoDB;\n"
        let format2 = "-- BerryDB backup; format=2; engine=mysql; server=8.4; consistency=none\n"
        #expect(try lacksTimeZone("-- BerryDB backup — shop\n" + table) == expected)
        #expect(try lacksTimeZone(format2 + table) == expected)
        #expect(try !lacksTimeZone(format2 + "SET SESSION time_zone = '+00:00';\n" + table))
    }

    /// The first format has each table followed by its rows, the second one
    /// all tables first, so that the rows need not be read.
    @Test func theRowsAreReadOnlyWhereTablesCanFollow() throws {
        let first = "\n-- TABLE: a\nCREATE TABLE `a` (\n  `id` int NOT NULL\n);\n\n-- Data: a\nINSERT INTO `a` VALUES\n  (1);\n"
        let second = "\n-- TABLE: b\nCREATE TABLE `b` (\n  `at` timestamp NULL\n);\n\n-- Data: b\nINSERT INTO `b` VALUES\n  (NULL);\n"
        #expect(try lacksTimeZone("-- BerryDB backup — shop\n" + first + second))
        let header = "-- BerryDB backup; format=2; engine=mysql; server=8.4; consistency=none\n"
        #expect(try !lacksTimeZone(header + first + second))
        #expect(throws: CancellationError.self) { try lacksTimeZone(header + first, isStopped: { true }) }
    }

    @Test func aFileThatCannotBeRestoredIsRefused() throws {
        let head = "-- BerryDB backup; format=2; engine=sqlite; server=3; consistency=none\n"
        let end = "SELECT 1;\n-- BerryDB backup complete\n"
        try check(head + end, for: .sqlite)
        try check(head + end + "\n", for: .libsql)
        #expect(throws: BackupFileError.otherEngine(.sqlite)) { try check(head + end, for: .mysql) }
        #expect(throws: BackupFileError.incomplete) { try check(head + "SELECT 1;\n", for: .sqlite) }
        #expect(throws: BackupFileError.incomplete) { try check(head + end + "DELETE FROM a;", for: .sqlite) }
        #expect(throws: BackupFileError.unknownFormat) { try check("-- BerryDB backup; format=3\n" + end, for: .sqlite) }
        try check("-- BerryDB backup — old\nSELECT 1;", for: .mysql)
        try check("SELECT 1;", for: .mysql)
        try check("", for: .mysql)
    }
}

/// Files in the layout of version 1.2.2.
@Suite("Backups of earlier versions")
struct LegacyBackupReaderTests {
    private static let head = "-- BerryDB backup — my server\n"

    @Test func format1MySQLProcedureIsOneStatement() async throws {
        let table = "CREATE TABLE a (id int)"
        let view = "CREATE ALGORITHM=UNDEFINED DEFINER=`root`@`%` SQL SECURITY DEFINER VIEW `v` AS select 1"
        let procedure = "CREATE DEFINER=`root`@`%` PROCEDURE `p`()\nBEGIN\n  DELETE FROM a;\n\n  -- it's; all\n  DELETE FROM b;\nEND"
        let trigger = "CREATE DEFINER=`root`@`%` TRIGGER `t` AFTER INSERT ON `a` FOR EACH ROW BEGIN SET @a = 1; DELETE FROM b; END"
        let script = """
            \(Self.head)
            -- TABLE: a
            \(table);

            -- Data: a
            INSERT INTO `a` (`id`) VALUES
              ('
            -- TRIGGER: x
            ');


            -- VIEW: v
            \(view);

            -- PROCEDURE: p
            \(procedure);

            -- TRIGGER: t
            \(trigger);

            """
        let statements = try await readScript(script, syntax: .mysql)
        #expect(statements.map(\.sql) == [table, "INSERT INTO `a` (`id`) VALUES\n  ('\n-- TRIGGER: x\n')", view, procedure, trigger])
        let lines = script.split(separator: "\n", omittingEmptySubsequences: false)
        for statement in statements {
            #expect(lines[statement.lineNumber - 1].hasPrefix(statement.sql.prefix { $0 != "\n" }))
        }
        // The same text without the header is a script like any other.
        await #expect(throws: SQLStreamError.self) { try await readScript(String(script.dropFirst(Self.head.count)), syntax: .mysql) }
    }

    @Test func format1SQLServerModulesAreOneStatement() async throws {
        let procedure = "/* The; one */\ncreate   proc [dbo].[p] as\nDECLARE @a int;\nDELETE FROM a;\nDELETE FROM b;"
        let trigger = "CREATE TRIGGER t ON a AFTER INSERT AS\nDELETE FROM b;\nDELETE FROM c;"
        let script = """
            \(Self.head)
            -- TABLE: a
            CREATE TABLE [a] ([p] nvarchar(9));

            -- Data: a
            INSERT INTO [a] ([p]) VALUES
              (N'C:\\');


            -- TABLE: empty
            CREATE TABLE [empty] ([id] int);

            -- Data: empty


            -- PROCEDURE: p
            \(procedure)

            -- TRIGGER: t
            \(trigger)

            """
        let read = try await readScript(script, syntax: .sqlserver).map(\.sql)
        #expect(read.count == 5)
        #expect(read[1].hasSuffix("(N'C:\\')"))
        #expect(read.suffix(2) == [procedure, trigger])
    }

    @Test func format1SQLServerModuleCanStartWithANestedComment() async throws {
        let procedure = "/* was: /* old; */ gone */\nCREATE PROCEDURE p AS\nDELETE FROM a;\nDELETE FROM b;"
        let read = try await readScript("\(Self.head)\n-- PROCEDURE: p\n\(procedure)\n", syntax: .sqlserver)
        #expect(read.map(\.sql) == [procedure])
    }

    /// The mysql client knows nothing of the headings.
    @Test func format1IsNotForTheMySQLClient() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("client-\(UUID().uuidString).sql")
        defer { try? FileManager.default.removeItem(at: url) }
        let format2 = "-- BerryDB backup; format=2; engine=mysql; server=8; consistency=none\n"
        for (text, driver, isUnsafe) in [
            (Self.head, DriverID.mysql, true), (Self.head, .postgres, false), (Self.head, .sqlite, false),
            (format2, .mysql, false), ("-- MySQL dump 10.13\n", .mysql, false),
        ] {
            try Data(text.utf8).write(to: url)
            #expect(BackupFileHeader.isUnsafeForClient(url, of: driver) == isUnsafe, "\(text) \(driver)")
        }
    }

    @Test func format1PostgresTriggerStaysSplit() async throws {
        let function = "CREATE FUNCTION f() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN DELETE FROM b; RETURN NEW; END $$"
        let trigger = "CREATE TRIGGER t AFTER INSERT ON a FOR EACH ROW EXECUTE FUNCTION f()"
        let read = try await readScript(
            "\(Self.head)\n-- FUNCTION: f\n\(function);\n\n-- TRIGGER: t\n\(trigger);\nALTER TABLE a DISABLE TRIGGER t;\n", syntax: .postgres
        )
        #expect(read.map(\.sql) == [function, trigger, "ALTER TABLE a DISABLE TRIGGER t"])
    }

    /// A heading that names something else, or a definition cut short, stops
    /// the run before the object in front of it, whose end is then unknown.
    @Test(arguments: [
        ("CREATE PROCEDURE p AS DELETE FROM a;\n\n-- TRIGGER: t\nDELETE FROM b;\n", 7),
        ("CREATE PROCEDURE p AS DELETE FROM a;\n\n-- TABLE: t\nDELETE FROM b;\n", 7),
        ("CREATE PROCEDURE p AS DELETE FROM a;\n\n-- TRIGGER: t\nCREATE VIEW t AS SELECT 1;\n", 7),
        ("CREATE PROCEDURE p AS DELETE FROM a;\n\n-- TRIGGER: t\nCREATE TRIGGER t ON a AFTER INSERT AS DELETE", 7),
        ("SET ANSI_NULLS ON;\nCREATE PROCEDURE p AS DELETE FROM a; DELETE FROM b;\n", 4),
        ("CREATE PROCEDURE p AS DELETE FROM a; DELETE", 4),
    ])
    func damagedBlocksStopTheRun(blocks: String, line: Int) async throws {
        for syntax in [SQLStreamReader.Syntax.mysql, .sqlserver] {
            await #expect(throws: SQLStreamError.damagedBackup(lineNumber: line)) {
                try await readScript("\(Self.head)\nSELECT 1;\n-- PROCEDURE: p\n\(blocks)", syntax: syntax)
            }
            var splitter = SQLScriptSplitter(syntax: syntax, isFormat1Backup: true), handedOut: [SQLStreamStatement] = []
            #expect(throws: SQLStreamError.self) {
                try splitter.feed(Data("\(Self.head)\nSELECT 1;\n-- PROCEDURE: p\n\(blocks)".utf8), into: &handedOut)
                try splitter.finish(into: &handedOut)
            }
            // SQL Server syntax keeps the comments before a statement.
            #expect(handedOut.count == 1)
            #expect(handedOut.first?.sql.hasSuffix("SELECT 1") == true)
        }
    }
}
