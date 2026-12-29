import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverMySQL

@Suite("Modes that hide parts of a MySQL definition")
struct MySQLHidingModesTests {
    /// As `@@sql_mode` lists them on MariaDB 11.8 and MySQL 8.4.
    @Test(arguments: [
        ("", true, [], [], [], []),
        ("STRICT_TRANS_TABLES,NO_ENGINE_SUBSTITUTION,ANSI_QUOTES", true, [], [], [], []),
        ("REAL_AS_FLOAT,PIPES_AS_CONCAT,ANSI_QUOTES,IGNORE_SPACE,ANSI", true, ["ANSI"], ["ANSI"], ["ANSI"], ["ANSI"]),
        ("REAL_AS_FLOAT,PIPES_AS_CONCAT,ANSI_QUOTES,IGNORE_SPACE,ONLY_FULL_GROUP_BY,ANSI", false, [], ["ANSI"], ["ANSI"], ["ANSI"]),
        (
            "PIPES_AS_CONCAT,ANSI_QUOTES,ORACLE,NO_KEY_OPTIONS,NO_TABLE_OPTIONS,NO_FIELD_OPTIONS", true, ["ORACLE", "NO_FIELD_OPTIONS"],
            ["ORACLE", "NO_FIELD_OPTIONS", "NO_KEY_OPTIONS"], ["ORACLE", "NO_FIELD_OPTIONS", "NO_KEY_OPTIONS", "NO_TABLE_OPTIONS"], ["ORACLE"]
        ),
        ("NO_FIELD_OPTIONS", true, ["NO_FIELD_OPTIONS"], ["NO_FIELD_OPTIONS"], ["NO_FIELD_OPTIONS"], []),
        ("NO_KEY_OPTIONS", true, [], ["NO_KEY_OPTIONS"], ["NO_KEY_OPTIONS"], []),
        ("NO_TABLE_OPTIONS", true, [], [], ["NO_TABLE_OPTIONS"], []),
        ("NO_DIR_IN_CREATE", false, [], [], ["NO_DIR_IN_CREATE"], []),
    ] as [(String, Bool, [String], [String], [String], [String])])
    func theModesAreNamed(mode: String, hidesColumns: Bool, columns: [String], keys: [String], tables: [String], views: [String]) {
        let hiding = HidingModes(mode, hidesColumnsInANSI: hidesColumns)
        #expect(hiding.ofColumns == columns && hiding.ofKeys == keys && hiding.of(.table) == tables && hiding.of(.view) == views)
        #expect(hiding.of(.function).isEmpty && hiding.of(.trigger).isEmpty)
        #expect(hiding.quotesNamesAsANSI == mode.contains("ANSI_QUOTES"))
    }

    /// The whole text, or the word that a part is missing.
    @Test func aTextWithoutAPartSaysSo() throws {
        let sql = "CREATE TABLE \"t\" (\n  \"a\" int\n)"
        let (hiding, plain) = (HidingModes("ANSI,NO_KEY_OPTIONS", hidesColumnsInANSI: false), HidingModes("ANSI_QUOTES", hidesColumnsInANSI: false))
        #expect(plain.marking(sql, .table) == sql && plain.refusal(.table) == nil && hiding.marking(sql, .procedure) == sql)
        let marked = hiding.marking(sql, .table), lines = marked.split(separator: "\n", maxSplits: 1)
        #expect(lines.first?.hasPrefix("-- ") == true && lines.first?.contains("ANSI, NO_KEY_OPTIONS") == true)
        #expect(lines.last.map(String.init) == sql)
        // A comment for whoever takes it apart.
        #expect(CreateTableText(marked, quotesNames: true)?.columns.map(\.name) == ["a"])
        #expect(try #require(hiding.refusal(.table)).localizedDescription.contains("ANSI, NO_KEY_OPTIONS"))
        #expect(HidingModes("NO_KEY_OPTIONS", hidesColumnsInANSI: false).refusal(.view) == nil)
    }

    /// The example is something that the mode hides.
    @Test(arguments: [
        ("ANSI", .table, .engine), ("ANSI", .view, .definer), ("NO_FIELD_OPTIONS", .table, .autoIncrement),
        ("MYSQL40", .table, .onUpdate), ("NO_KEY_OPTIONS", .table, .keyBlockSize), ("NO_DIR_IN_CREATE", .table, .dataDirectory),
    ] as [(String, SchemaObjectKind, HiddenPart)])
    func theExampleFitsTheMode(mode: String, kind: SchemaObjectKind, part: HiddenPart) {
        #expect(HidingModes(mode, hidesColumnsInANSI: true).marking("", kind) == "-- \(DriverError.partsLeftOut(by: [mode], such: part))\n")
        #expect(Set(HiddenPart.allCases.map { DriverError.partsLeftOut(by: [mode], such: $0) }).count == HiddenPart.allCases.count)
    }

    /// ONLY_FULL_GROUP_BY and NO_AUTO_CREATE_USER say nothing about a text.
    @Test(arguments: [
        ("", ""),
        ("ONLY_FULL_GROUP_BY,STRICT_TRANS_TABLES,NO_ENGINE_SUBSTITUTION", "ONLY_FULL_GROUP_BY,STRICT_TRANS_TABLES,NO_ENGINE_SUBSTITUTION"),
        ("ANSI_QUOTES,NO_BACKSLASH_ESCAPES,PAD_CHAR_TO_FULL_LENGTH", "ANSI_QUOTES,NO_BACKSLASH_ESCAPES,PAD_CHAR_TO_FULL_LENGTH"),
        ("REAL_AS_FLOAT,PIPES_AS_CONCAT,ANSI_QUOTES,IGNORE_SPACE,ONLY_FULL_GROUP_BY,ANSI,STRICT_ALL_TABLES", "ONLY_FULL_GROUP_BY,STRICT_ALL_TABLES"),
        ("PIPES_AS_CONCAT,ANSI_QUOTES,IGNORE_SPACE,ORACLE,NO_KEY_OPTIONS,NO_TABLE_OPTIONS,NO_FIELD_OPTIONS,NO_AUTO_CREATE_USER",
         "NO_AUTO_CREATE_USER"),
        ("ANSI_QUOTES,NO_TABLE_OPTIONS", "ANSI_QUOTES"), ("NO_DIR_IN_CREATE,STRICT_ALL_TABLES", "STRICT_ALL_TABLES"),
    ])
    func onlyWhatHidesIsTakenOut(mode: String, left: String) {
        #expect(HidingModes.takenOut(of: mode) == left)
        #expect(HidingModes(left, hidesColumnsInANSI: true).ofTables.isEmpty)
    }

    @Test func aColumnWithAHiddenAttributeIsNotChanged() {
        let sql = "CREATE TABLE \"t\" (\n  \"a\" int(11) NOT NULL,\n  \"b\" int(11) GENERATED ALWAYS AS (1) VIRTUAL\n)"
        let columns = MySQLIntrospector.columnDefinitions(in: sql, mode: "", timestampsAreImplicit: false, hiddenBy: "NO_FIELD_OPTIONS")
        #expect(columns.map(\.obstacle) == Array(repeating: .attribute("sql_mode = NO_FIELD_OPTIONS"), count: 2))
        let whole = MySQLIntrospector.columnDefinitions(in: sql, mode: "", timestampsAreImplicit: false)
        #expect(whole.map(\.obstacle) == [nil, .generated])
    }

    /// The statement with the text runs in the mode of the session.
    @Test(arguments: [
        ("ORACLE", ["d", "e"]), ("MAXDB", ["f", "g"]), ("ANSI", []), ("", []),
    ] as [(String, [String])])
    func aTypeThatTheModeReadsAsAnotherIsNotWrittenBack(mode: String, blocked: [String]) {
        let sql = """
            CREATE TABLE `t` (
              `a` int(11) DEFAULT NULL,
              `b` datetime DEFAULT NULL,
              `c` mediumblob DEFAULT NULL,
              `d` date DEFAULT NULL,
              `e` blob DEFAULT NULL,
              `f` timestamp NULL DEFAULT NULL,
              `g` timestamp(3) NULL DEFAULT NULL
            ) ENGINE=InnoDB
            """
        let columns = MySQLIntrospector.columnDefinitions(in: sql, mode: mode, timestampsAreImplicit: false)
        #expect(columns.filter { $0.obstacle == .attribute("sql_mode = \(mode)") }.map(\.name) == blocked)
        #expect(columns.filter { $0.obstacle != nil }.count == blocked.count)
    }

    /// A function that ORACLE replaces, unless its schema is named. Neither a
    /// name nor a text is one.
    @Test func aFunctionThatTheModeReplacesIsNotWrittenBack() throws {
        let sql = """
            CREATE TABLE `t` (
              `a` varchar(20) DEFAULT concat('a','b'),
              `b` varchar(20) DEFAULT mariadb_schema.concat('a','b'),
              `c` varchar(20) DEFAULT 'concat(1)' COMMENT 'trim(',
              `d` varchar(20) GENERATED ALWAYS AS (lpad(`a`,3,' ')) VIRTUAL,
              `e` varchar(20) GENERATED ALWAYS AS (upper(`replace`)) VIRTUAL,
              `f` int(11) DEFAULT NULL CHECK (length(`a`) > 1),
              `g` varchar(20) NOT NULL DEFAULT '',
              CONSTRAINT `one` CHECK (trim(`a`) <> 'x'),
              CONSTRAINT `two` CHECK (`a` <> 'trim(')
            ) ENGINE=InnoDB
            """
        func columns(_ mode: String) -> [ColumnDefinition] {
            MySQLIntrospector.columnDefinitions(in: sql, mode: mode, timestampsAreImplicit: false)
        }
        let oracle = ColumnDefinition.Obstacle.attribute("sql_mode = ORACLE")
        #expect(columns("ORACLE,STRICT_ALL_TABLES").map(\.obstacle) == [oracle, nil, nil, oracle, .generated, oracle, nil])
        #expect(columns("STRICT_ALL_TABLES").compactMap(\.obstacle) == [.generated, .generated])
        #expect(columns("EMPTY_STRING_IS_NULL").last?.obstacle == .attribute("sql_mode = EMPTY_STRING_IS_NULL"))

        let table = try #require(CreateTableText(sql, quotesNames: true))
        let checks = MySQLIntrospector.checks(in: table, writtenIn: ["ORACLE"])
        #expect(checks.filter { $0.obstacle == "sql_mode = ORACLE" }.map(\.name) == [nil, "one"])
        #expect(checks.allSatisfy { $0.extras.isEmpty })
        #expect(MySQLIntrospector.checks(in: table, writtenIn: ["ANSI"]) == MySQLIntrospector.checks(in: table))
    }

    /// MariaDB shows an option that the engine does not know in a comment.
    @Test func anOptionInACommentIsNotLost() {
        let sql = """
            CREATE TABLE `t` (
              `a` int(11) DEFAULT NULL /* `level`=3 */,
              `b` int DEFAULT NULL /*!80023 INVISIBLE */
            ) ENGINE=InnoDB
            """
        let columns = MySQLIntrospector.columnDefinitions(in: sql, mode: "", timestampsAreImplicit: false)
        #expect(columns.map(\.obstacle) == [.attribute("/* `level`=3 */"), nil])
    }
}

/// Runs without a server.
@Suite("Mode of a MySQL session while definitions are read")
struct MySQLDefinitionModeTests {
    private static let show = "SHOW CREATE TABLE `berry`.`t`"
    private static let inNoMode = "SET STATEMENT sql_mode=0 FOR " + show
    private let object = SchemaObject(kind: .table, name: "t", database: "berry")

    private func withStub(
        _ mode: String, version: String = "11.8.2-MariaDB", commentSum: String = "3",
        _ body: (MySQLStatementStubServer, MySQLDriverConnection, MySQLIntrospector) async throws -> Void
    ) async throws {
        let stub = try await MySQLStatementStubServer(version: version, sqlMode: mode, commentSum: commentSum)
        let connection = try await MySQLDriverConnection(config: ConnectionConfig(
            driver: .mysql, name: "mode", host: "127.0.0.1", port: stub.port,
            username: "berry", password: "secret", database: "berry", tlsMode: .disable
        ))
        var failure: (any Error)?
        do {
            try await body(stub, connection, try #require(connection.introspector as? MySQLIntrospector))
        } catch {
            failure = error
        }
        try await stub.stop()
        await connection.close()
        if let failure { throw failure }
    }

    /// A proxy that does not know SET STATEMENT gets none for a mode that
    /// changes nothing in the text, and the mode is asked for once.
    @Test(arguments: ["NO_TABLE_OPTIONS", "STRICT_TRANS_TABLES,ANSI_QUOTES"])
    func theModeIsReadOnceAndSetOnlyWhereItCounts(mode: String) async throws {
        try await withStub("STRICT_TRANS_TABLES") { stub, connection, introspector in
            for _ in 0..<3 { #expect(try await introspector.ddl(of: object) == MySQLStatementStubServer.definition) }
            var seen = try await stub.observed()
            #expect(seen.definitions == Array(repeating: Self.show, count: 3) && seen.modeReads == 1)

            for try await _ in connection.execute("SET SESSION sql_mode = '\(mode)'") {}
            for _ in 0..<2 { #expect(try await introspector.ddl(of: object) == MySQLStatementStubServer.definition) }
            seen = try await stub.observed()
            #expect(seen.definitions.suffix(2) == [Self.inNoMode, Self.inNoMode] && seen.modeReads == 2)
        }
    }

    /// The mode is not read while a statement that can change it is on its way.
    @Test func aModeThatIsBeingSetCounts() async throws {
        try await withStub("") { stub, connection, introspector in
            _ = try await introspector.ddl(of: object)
            try await stub.hold(.execute)
            let setting = Task { for try await _ in connection.execute("SET SESSION sql_mode = 'ANSI'") {} }
            try await stub.wait { $0.held[.execute] == 1 }
            let reading = Task { try await introspector.ddl(of: object) }
            try await stub.release(.execute)
            try await setting.value
            _ = try await reading.value
            #expect(try await stub.observed().definitions == [Self.show, Self.inNoMode])
        }
    }

    @Test func aServerWithoutAModeForOneStatementGetsTheWord() async throws {
        try await withStub("ANSI", version: "8.4.13") { stub, _, introspector in
            let text = try await introspector.ddl(of: object)
            #expect(text.hasPrefix("-- ") && text.hasSuffix("\n" + MySQLStatementStubServer.definition) && text.contains("ANSI"))
            #expect(try await stub.observed().definitions == [Self.show])
        }
    }

    /// A statement made of a column without its AUTO_INCREMENT would take it
    /// away. What the server says of its version does not decide.
    @Test(arguments: [
        ("8.4.13", "3", false), ("5.7.44", "3", false), ("10.0.38-MariaDB", "3", false), ("proxy", "3", false),
        ("8.0.30", "7", true), ("5.5.5-11.8.2-MariaDB", "7", true), ("proxy", "7", true), ("8.4.13", "1", true),
    ])
    func aServerThatHidesPartsOfAColumnIsKnown(version: String, commentSum: String, isBlocked: Bool) async throws {
        try await withStub("ANSI", version: version, commentSum: commentSum) { stub, _, introspector in
            for _ in 0..<2 {
                let columns = try await introspector.columnDefinitions(of: TableRef(database: "berry", name: "t"))
                #expect(columns.map(\.obstacle) == [isBlocked ? .attribute("sql_mode = ANSI") : nil])
            }
            let seen = try await stub.observed()
            #expect(seen.definitions == [Self.show, Self.show] && seen.commentSums == 1)
        }
    }

    /// A statement made on a connection of the app's own runs elsewhere, in
    /// the mode that the server gives a session.
    @Test func theModeThatWasTakenOutStillDecides() async throws {
        try await withStub("ORACLE,NO_TABLE_OPTIONS") { stub, connection, introspector in
            await connection.readDefinitionsWhole()
            let table = TableRef(database: "berry", name: "t")
            let columns = try await introspector.columnDefinitions(of: table)
            #expect(columns.map(\.obstacle) == [.attribute("sql_mode = ORACLE")])
            #expect(try await stub.observed().definitions == [Self.show])
            #expect(try await connection.laterMode() == "ORACLE,NO_TABLE_OPTIONS")
        }
    }
}

@Suite("MySQL definitions in every mode", .serialized, .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct MySQLDefinitionModeServerTests {
    private static let modes = [
        "ANSI", "ORACLE", "MSSQL", "POSTGRESQL", "DB2", "MAXDB", "NO_FIELD_OPTIONS", "NO_TABLE_OPTIONS", "NO_KEY_OPTIONS",
        "ANSI_QUOTES", "NO_BACKSLASH_ESCAPES", "EMPTY_STRING_IS_NULL", "NO_DIR_IN_CREATE",
    ]

    private static func open(_ server: TestServer) async throws -> MySQLDriverConnection {
        try await MySQLDriverConnection(config: ConnectionConfig(
            driver: .mysql, name: server.label, host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
    }

    /// As a person does, so that the connection knows of it.
    private func set(_ mode: String, on connection: MySQLDriverConnection) async throws {
        for try await _ in connection.execute("SET SESSION sql_mode = '\(mode)'") {}
    }

    /// Nothing is missing without a word: a part is there, or its reader says
    /// that it cannot tell. MySQL takes no more than ANSI, ANSI_QUOTES,
    /// NO_BACKSLASH_ESCAPES and NO_DIR_IN_CREATE of these modes.
    @Test(arguments: TestServer.mysqlFamily)
    func noModeHidesAPartWithoutAWord(server: TestServer) async throws {
        let connection = try await Self.open(server)
        let table = "berry_modes_\(UUID().uuidString.prefix(8).lowercased())", view = table + "_v"
        var failure: (any Error)?
        do {
            for sql in [
                "SET SESSION sql_mode = ''",
                """
                CREATE TABLE \(table) (
                    id int NOT NULL AUTO_INCREMENT, spare int DEFAULT 1 INVISIBLE,
                    seen timestamp NULL DEFAULT NULL ON UPDATE CURRENT_TIMESTAMP, born date, doc blob, code varchar(20) COMMENT 'why',
                    tag varchar(40) DEFAULT (concat('a', 'b')), bare varchar(5) NOT NULL DEFAULT '',
                    PRIMARY KEY (id), KEY by_code (code) COMMENT 'to find it', CHECK (trim(tag) <> 'x')
                ) ENGINE = InnoDB DEFAULT CHARSET = latin1 COMMENT = 'the table'
                """,
                "CREATE SQL SECURITY INVOKER VIEW \(view) AS SELECT id FROM \(table)",
            ] { _ = try await connection.queryAll(sql) }
            try await check(table, view, on: connection, server)
        } catch {
            failure = error
        }
        for sql in ["DROP VIEW IF EXISTS \(view)", "DROP TABLE IF EXISTS \(table)"] { _ = try? await connection.queryAll(sql) }
        await connection.close()
        if let failure { throw failure }
    }

    private func check(_ table: String, _ view: String, on connection: MySQLDriverConnection, _ server: TestServer) async throws {
        let isMariaDB = try await connection.queryAll("SELECT VERSION()").first?.text(0)?.contains("MariaDB") == true
        let introspector = try #require(connection.introspector as? MySQLIntrospector)
        let ref = TableRef(database: server.database, name: table)
        let objects = [
            SchemaObject(kind: .table, name: table, database: server.database),
            SchemaObject(kind: .view, name: view, database: server.database),
        ]
        func definitions(_ reader: MySQLIntrospector) async throws -> [String] {
            [try await reader.ddl(of: objects[0]), try await reader.ddl(of: objects[1])]
        }
        let whole = try await definitions(introspector)
        for part in ["AUTO_INCREMENT", "INVISIBLE", "ON UPDATE", "ENGINE=InnoDB", "latin1", "COMMENT='the table'", "'to find it'"] {
            #expect(whole[0].contains(part), "\(part)")
        }
        #expect(whole[1].contains("DEFINER=") && whole[1].contains("SQL SECURITY INVOKER"))
        let columns = try await introspector.columnDefinitions(of: ref).map { $0.text?.definition }
        let properties = try await introspector.indexProperties(of: ref)
        #expect(columns.count == 8 && properties != nil)

        var tried: Set<String> = []
        for mode in Self.modes {
            // The server does not know this one.
            guard (try? await set(mode, on: connection)) != nil else { continue }
            tried.insert(mode)
            let session = try await connection.queryAll("SELECT @@SESSION.sql_mode").first?.text(0)
            // MySQL puts names in the quotes of the session.
            let isSpelledAlike = isMariaDB || mode != "ANSI_QUOTES"
            let isShort = !isMariaDB && ["ANSI", "NO_DIR_IN_CREATE"].contains(mode)
            let shown = try await definitions(introspector)
            #expect(shown[0].hasPrefix("-- ") == isShort && shown[1].hasPrefix("-- ") == (isShort && mode == "ANSI"), "\(mode)")
            if isSpelledAlike, !isShort { #expect(shown == whole, "\(mode)") }

            let another = ["ORACLE": ["born", "doc", "tag"], "MAXDB": ["seen"], "EMPTY_STRING_IS_NULL": ["bare"]]
            let blocked: [String] = isMariaDB ? another[mode] ?? [] : []
            func expectObstacles(_ reader: MySQLIntrospector) async throws {
                let found = try await reader.columnDefinitions(of: ref)
                #expect(found.count == columns.count)
                for (column, text) in zip(found, columns) where column.obstacle == nil && isSpelledAlike {
                    #expect(column.text?.definition == text, "\(mode) \(column.name)")
                }
                #expect(found.filter { $0.obstacle != nil }.map(\.name) == blocked, "\(mode)")
                let checks = try await reader.checks(of: ref, in: TableRules())
                #expect(checks?.map(\.obstacle) == [isMariaDB && mode == "ORACLE" ? "sql_mode = ORACLE" : nil], "\(mode)")
            }
            try await expectObstacles(introspector)

            let options = try await introspector.indexProperties(of: ref)
            #expect(options == (isMariaDB || mode != "ANSI" ? properties : nil), "\(mode)")
            if isShort {
                await #expect(throws: DriverError.self) {
                    try await introspector.schemaDump(of: objects, wholeDatabase: false, forBackup: true)
                }
            } else {
                let dump = try await introspector.schemaDump(of: objects, wholeDatabase: false, forBackup: true)
                #expect(dump.beforeRows.first?.statements.first?.contains("COMMENT='the table'") == true, "\(mode)")
            }
            #expect(try await connection.queryAll("SELECT @@SESSION.sql_mode").first?.text(0) == session, "\(mode)")

            // As on a connection that the app opens for itself, where the
            // server gives this mode.
            let own = try await Self.open(server)
            do {
                try await set(mode, on: own)
                await own.readDefinitionsWhole()
                let reader = try #require(own.introspector as? MySQLIntrospector)
                if isSpelledAlike { #expect(try await definitions(reader) == whole, "\(mode)") }
                try await expectObstacles(reader)
                #expect(try await reader.catalogFacts(scope: .schemas([ref.database ?? ""])).sqlMode == session, "\(mode)")
                let dump = try await reader.schemaDump(of: objects, wholeDatabase: false, forBackup: true)
                #expect(dump.beforeRows.first?.statements.first?.contains("COMMENT='the table'") == true, "\(mode)")
            } catch {
                await own.close()
                throw error
            }
            await own.close()
        }
        #expect(tried.isSuperset(of: isMariaDB ? ["ANSI", "ORACLE", "NO_FIELD_OPTIONS"] : ["ANSI"]))
    }
}
