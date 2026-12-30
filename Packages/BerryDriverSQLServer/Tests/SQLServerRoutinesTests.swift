import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverSQLServer

/// The statements that the driver sent for `body`, without those that it asks
/// about its own session, which stand at the start of a batch.
func statementsHeard(_ body: () async throws -> Void) async rethrows -> [String] {
    let heard = Heard()
    try await StatementText.$listener.withValue({ heard.add($0) }) { try await body() }
    return heard.texts.filter { !$0.contains("@@") && !$0.hasPrefix("SET ") }
}

/// An introspector of a `TDSStubServer`, which answers a question of the
/// catalog without a row where `script` gives no answer.
func withStubIntrospector(
    script: (@Sendable (String) -> TDSStubServer.Reply?)? = nil,
    _ body: @escaping @Sendable (SQLServerIntrospector) async throws -> Void
) async throws {
    let stub = try TDSStubServer(script: script)
    defer { stub.stop() }
    let port = stub.port
    try await within {
        let connection = try await SQLServerConnection(config: ConnectionConfig(
            driver: .sqlserver, name: "stub", host: "127.0.0.1", port: port, username: "sa", password: "not-a-password", tlsMode: .disable
        ))
        try await body(SQLServerIntrospector(connection: connection))
        await connection.close()
    }
}

@Suite("Modules of SQL Server")
struct SQLServerRoutinesTests {
    /// A module, by default a procedure `dbo.p` that the login may read, from
    /// a row of each statement.
    private func entry(
        schema: String? = "dbo", name: String = "p", table: (schema: String, name: String)? = nil, type: String = "P",
        bytes: Int64? = 40, isEncrypted: Int64? = 0, mayView: Int64? = nil, quoted: Bool = true, nulls: Bool = true,
        runsAs: Int64? = nil, account: String? = nil, owner: String? = nil, isDisabled: Bool? = nil, isInstead: Bool? = nil,
        events: [Int64]? = nil, hasDetails: Bool = true, missing: RoutineGap? = nil
    ) throws -> RoutineEntry {
        func text(_ value: String?) -> BerryValue { value.map { .text($0) } ?? .null }
        func number(_ value: Int64?) -> BerryValue { value.map { .int($0) } ?? .null }
        func bit(_ value: Bool?) -> BerryValue { value.map { .bool($0) } ?? .null }
        var row: [BerryValue] = [.int(7), text(schema), .text(name), text(table?.schema), text(table?.name), .text(type)]
        row += [.text("2026-12-29T04:21:09.887"), .timestamp(Date(timeIntervalSince1970: 1_000), hasTimezone: false)]
        row += [bit(isDisabled), bit(isInstead)]
        var details: [BerryValue] = [.int(7), number(bytes), number(isEncrypted), number(mayView), bit(quoted), bit(nulls)]
        details += [number(runsAs), text(account), text(owner)]
        let ran = events.map { [.int(7)] + $0.map(number) }
        return try #require(
            SQLServerIntrospector.entry(from: row, details: hasDetails ? details : nil, events: ran, missing: missing)
        ).entry
    }

    private let types = "'P', 'FN', 'IF', 'TF', 'TR', 'PC', 'FS', 'FT', 'TA', 'AF'"

    // MARK: - Statements

    /// Without the length of a text, which waits for a lock also when the list
    /// is read with what is not committed.
    @Test func theListAsksForNamesAndDates() {
        #expect(SQLServerIntrospector.modulesSQL(in: .schemas(["dbo", "it's"]), version: nil) == """
            SELECT o.object_id, s.name, o.name, ps.name, p.name, RTRIM(o.type), CONVERT(varchar(30), o.modify_date, 126), \
            DATEADD(SECOND, DATEDIFF(SECOND, GETDATE(), GETUTCDATE()), o.modify_date),
                   t.is_disabled, t.is_instead_of_trigger
            FROM sys.objects o
            JOIN sys.schemas s ON s.schema_id = o.schema_id
            LEFT JOIN sys.triggers t ON t.object_id = o.object_id
            LEFT JOIN sys.objects p ON p.object_id = o.parent_object_id
            LEFT JOIN sys.schemas ps ON ps.schema_id = p.schema_id
            WHERE o.type IN (\(types)) AND o.is_ms_shipped = 0 AND s.name IN ('dbo', 'it''s')
            UNION ALL
            SELECT t.object_id, NULL, t.name, NULL, NULL, RTRIM(t.type), CONVERT(varchar(30), t.modify_date, 126), \
            DATEADD(SECOND, DATEDIFF(SECOND, GETDATE(), GETUTCDATE()), t.modify_date),
                   t.is_disabled, t.is_instead_of_trigger
            FROM sys.triggers t WHERE t.parent_class = 0 AND t.is_ms_shipped = 0
            """)
    }

    @Test func detailsAreAskedByNumber() {
        #expect(SQLServerIntrospector.detailsSQL(of: [5, 900]) == """
            SELECT object_id, DATALENGTH(definition), OBJECTPROPERTY(object_id, 'IsEncrypted'), \(rightWithoutText),
                   uses_quoted_identifier, uses_ansi_nulls, execute_as_principal_id,
                   CASE WHEN execute_as_principal_id > 0 THEN USER_NAME(execute_as_principal_id) END,
                   CASE WHEN execute_as_principal_id = -2 THEN USER_NAME(OBJECTPROPERTY(object_id, 'OwnerId')) END
            FROM sys.sql_modules WHERE object_id BETWEEN 5 AND 900 AND object_id IN (5, 900)
            """)
        #expect(SQLServerIntrospector.eventsSQL(of: [5]) == """
            SELECT object_id, MAX(CASE type_desc WHEN 'INSERT' THEN 1 ELSE 0 END), MAX(CASE type_desc WHEN 'UPDATE' THEN 1 ELSE 0 END),
                   MAX(CASE type_desc WHEN 'DELETE' THEN 1 ELSE 0 END)
            FROM sys.trigger_events WHERE object_id BETWEEN 5 AND 5 AND object_id IN (5) GROUP BY object_id
            """)
    }

    private let rightWithoutText = """
        CASE WHEN definition IS NULL THEN ISNULL(HAS_PERMS_BY_NAME(QUOTENAME(OBJECT_SCHEMA_NAME(object_id)) + '.' \
        + QUOTENAME(OBJECT_NAME(object_id)), 'OBJECT', 'VIEW DEFINITION'), HAS_PERMS_BY_NAME(DB_NAME(), 'DATABASE', 'VIEW DEFINITION')) END
        """

    /// The settings end with the batch, so the session keeps its own.
    @Test func aLimitHoldsForOneStatement() {
        #expect(SQLServerIntrospector.limited("SELECT N'a' AS b", to: 3_000)
            == "EXEC sys.sp_executesql N'SET LOCK_TIMEOUT 3000; SELECT N''a'' AS b'")
        #expect(SQLServerIntrospector.limited("SELECT 1", to: 0, uncommitted: true)
            == "EXEC sys.sp_executesql N'SET LOCK_TIMEOUT 0; SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED; SELECT 1'")
    }

    /// Since SQL Server 2022 the server names its time zone.
    @Test func theDateOfAChangeIsAskedInUniversalTime() {
        for (version, isNamed) in [(nil, false), (15, false), (16, true), (Int64.max, true)] as [(Int64?, Bool)] {
            let sql = SQLServerIntrospector.modulesSQL(in: .allUserSchemas, version: version)
            for object in ["o", "t"] {
                let named = "CONVERT(datetime, \(object).modify_date AT TIME ZONE CURRENT_TIMEZONE_ID() AT TIME ZONE 'UTC')"
                let offset = "DATEADD(SECOND, DATEDIFF(SECOND, GETDATE(), GETUTCDATE()), \(object).modify_date)"
                #expect(sql.contains(named) == isNamed && sql.contains(offset) != isNamed)
            }
        }
    }

    @Test func triggersOfTheDatabaseAreListed() throws {
        let trigger = try entry(schema: nil, name: "dbtr", type: "TR", isDisabled: true, isInstead: false)
        #expect(trigger.id == RoutineID(kind: .trigger, name: "dbtr"))
        #expect(trigger.facts.isDisabled == true && trigger.facts.timing == "AFTER" && trigger.facts.events.isEmpty)
    }

    private let unreadSchemas = """
        SELECT s.name FROM sys.schemas s
        WHERE s.name NOT IN ('sys', 'INFORMATION_SCHEMA') AND NOT (s.name IN ('dbo'))
          AND EXISTS (SELECT 1 FROM sys.objects o WHERE o.schema_id = s.schema_id AND o.type IN \
        ('P', 'FN', 'IF', 'TF', 'TR', 'PC', 'FS', 'FT', 'TA', 'AF') AND o.is_ms_shipped = 0)
        ORDER BY s.name
        """

    /// The stub gives no right and no module, so there are no details to ask
    /// for.
    @Test func aListIsReadWithTheseStatements() async throws {
        let schemas = unreadSchemas
        #expect(SQLServerIntrospector.unreadSchemasSQL(.allUserSchemas) == nil)
        try await withStubIntrospector { introspector in
            let heard = try await statementsHeard {
                let listing = try await introspector.routines(in: .schemas(["dbo"]))
                #expect(listing.entries.isEmpty && listing.gaps == [.missingRight("VIEW DEFINITION")])
            }
            #expect(heard == [
                "SELECT HAS_PERMS_BY_NAME(DB_NAME(), 'DATABASE', 'VIEW DEFINITION')",
                SQLServerIntrospector.limited(SQLServerIntrospector.modulesSQL(in: .schemas(["dbo"]), version: nil), to: 3_000),
                SQLServerIntrospector.limited(schemas, to: 3_000),
            ])
        }
    }

    @Test func textsAreReadWithTheseStatements() async throws {
        let ids = (0..<501).map { RoutineID(kind: $0 == 0 ? .procedure : .function, name: "r\($0)", database: "dbo") }
        let known = RoutineID(kind: .procedure, name: "secret", database: "dbo")
        let listing = RoutineListing(
            entries: [RoutineEntry(id: known, facts: RoutineFacts(settings: [], events: []), isRebuilt: false, gap: .encrypted)], gaps: [],
            serverIDs: Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($0.element, Int64($0.offset)) })
        )
        let right = rightWithoutText
        try await withStubIntrospector { introspector in
            let heard = try await statementsHeard {
                // Nothing is asked about a text whose absence the list explains,
                // and a module that the server does not find has no answer.
                let texts = try await introspector.routineTexts(of: [known] + ids, in: listing)
                #expect(texts == [known: RoutineText(form: .statement, gap: .encrypted)])
            }
            let first = (0..<500).map(String.init).joined(separator: ", ")
            func texts(_ ids: String, _ range: String) -> String {
                SQLServerIntrospector.limited("""
                    SELECT 'm' + CONVERT(varchar(12), object_id), DATALENGTH(definition), CONVERT(varbinary(max), definition),
                           OBJECTPROPERTY(object_id, 'IsEncrypted'), \(right)
                    FROM sys.sql_modules WHERE object_id BETWEEN \(range) AND object_id IN (\(ids))
                    """, to: 3_000)
            }
            // Only procedures have numbers, and the stub has no such view.
            #expect(heard == [
                texts(first, "0 AND 499"), SQLServerIntrospector.limited("SELECT OBJECT_ID('sys.numbered_procedures')", to: 3_000),
                texts("500", "500 AND 500"),
            ])
        }
    }

    /// The server reserves memory for a sort by the rows it guesses, and waits
    /// for it.
    @Test func noStatementSortsTexts() {
        for sql in [SQLServerIntrospector.textsSQL(of: [1, 2]), SQLServerIntrospector.detailsSQL(of: [1, 2])] {
            #expect(sql.contains("definition") && !sql.contains("ORDER BY") && !sql.contains("DISTINCT") && !sql.contains("ROW_NUMBER"))
        }
    }

    // MARK: - Why there is no text

    @Test func anEncryptedModuleIsNotAMissingRight() throws {
        // `IsEncrypted` is told to a login without the right as well.
        for mayView: Int64 in [0, 1] {
            #expect(try entry(bytes: nil, isEncrypted: 1, mayView: mayView).gap == .encrypted)
        }
    }

    @Test func aMissingRightIsNamed() throws {
        #expect(try entry(bytes: nil, mayView: 0).gap == .missingRight("VIEW DEFINITION"))
        #expect(try entry(bytes: nil, mayView: 1).gap == .notGiven)
        #expect(try entry().gap == nil)
    }

    @Test func aNullPropertySaysNothingAboutEncryption() throws {
        #expect(try entry(bytes: nil, isEncrypted: nil, mayView: 0).gap == .missingRight("VIEW DEFINITION"))
        #expect(try entry(bytes: nil, isEncrypted: nil, mayView: 1).gap == .notGiven)
        // The list had it, and `sys.sql_modules` has not.
        #expect(try entry(hasDetails: false).gap == .notGiven)
    }

    /// What is not known of it cannot be compared with a later reading.
    @Test func aLockedModuleHasNoMark() throws {
        let locked = try entry(isDisabled: true, hasDetails: false, missing: .locked)
        #expect(locked.gap == .locked && locked.mark == nil && locked.isRebuilt && locked.textBytes == nil)
        #expect(locked.facts.runsAs == nil && locked.facts.isDisabled == true)
        #expect(try entry(hasDetails: false, missing: .notReadYet).gap == .notReadYet)
        // No lock keeps back what the catalog never has.
        #expect(try entry(type: "PC", hasDetails: false, missing: .locked).gap == .otherLanguage("CLR"))
    }

    @Test func aModuleOfAnAssemblyIsOfAnotherLanguage() throws {
        for type in ["PC", "FS", "FT", "TA", "AF"] {
            let module = try entry(type: type, bytes: nil, isEncrypted: 0, mayView: 0)
            #expect(module.gap == .otherLanguage("CLR") && module.facts.language == "CLR")
        }
    }

    // MARK: - Facts

    @Test func eachTypeIsItsKind() throws {
        let kinds = try ["P", "FN", "IF", "TF", "TR", "PC", "FS", "FT", "TA", "AF"].map { try entry(type: $0).id.kind }
        #expect(kinds == [
            .procedure, .function, .function, .function, .trigger, .procedure, .function, .function, .trigger, .aggregate,
        ])
        #expect(SQLServerIntrospector.routine(type: "V", schema: "dbo", name: "v") == nil)
    }

    @Test func aTriggerHasItsTableAndWhatRunsIt() throws {
        let trigger = try entry(
            schema: "sales", name: "tr", table: ("sales", "orders"), type: "TR", isDisabled: false, isInstead: true, events: [1, 0, 1]
        )
        #expect(trigger.id == RoutineID(kind: .trigger, name: "tr", database: "sales", table: TableRef(database: "sales", name: "orders")))
        #expect(trigger.facts.timing == "INSTEAD OF" && trigger.facts.events == [.insert, .delete] && trigger.facts.isDisabled == false)
    }

    /// A GRANT leaves the date as it is.
    @Test func theMarkChangesWithTheRightToReadTheText() throws {
        let hidden = try entry(bytes: nil, mayView: 0).mark, readable = try entry().mark
        #expect(hidden == "2026-12-29T04:21:09.887/-" && readable == "2026-12-29T04:21:09.887/40")
    }

    @Test func aModuleHasItsDateItsSizeAndItsSettings() throws {
        let module = try entry(quoted: false, nulls: false)
        #expect(module.changedAt == Date(timeIntervalSince1970: 1_000))
        // Two bytes for each character on the server.
        #expect(module.textBytes == 20 && !module.isRebuilt && module.facts.language == "SQL")
        #expect(module.facts.settings == ["QUOTED_IDENTIFIER OFF", "ANSI_NULLS OFF"])
        #expect(try entry().facts.settings.isEmpty)
    }

    @Test func whoseRightsCountIsNotGuessed() throws {
        #expect(try entry().facts.runsAs == .caller)
        #expect(try entry(runsAs: -2, owner: "dbo").facts.runsAs == .owner("dbo"))
        #expect(try entry(runsAs: 5, account: "clerk").facts.runsAs == .account("clerk"))
        // The login may not see the account, or not the module.
        #expect(try entry(runsAs: 5).facts.runsAs == nil)
        #expect(try entry(bytes: nil, mayView: 0).facts.runsAs == nil)
        #expect(try entry(bytes: nil, isEncrypted: 1, mayView: 1).facts.runsAs == .caller)
        #expect(try entry(type: "IF").facts.runsAs == nil)
    }

    // MARK: - Texts

    private func text(_ id: Int64, _ text: String, length: Int64? = nil) -> [BerryValue] {
        let bytes = text.data(using: .utf16LittleEndian) ?? Data()
        return [.text("m\(id)"), .int(length ?? Int64(bytes.count)), .bytes(bytes)]
    }

    @Test func aCutTextIsAnError() {
        #expect {
            _ = try SQLServerIntrospector.texts(from: [text(1, "CREATE PROCEDURE p AS SELECT", length: 90)], numbered: [])
        } throws: { error in
            "\(error)" == "\(DriverError.incompleteCatalogAnswer)"
        }
    }

    @Test func aTextThatIsHeldBackHasAReason() throws {
        let texts = try SQLServerIntrospector.texts(
            from: [
                text(1, "CREATE PROCEDURE đ AS SELECT 1"), [.text("m2"), .null, .null, .null, .null], text(3, "CREATE PROCEDURE n AS SELECT 1"),
                [.text("m4"), .null, .null, .int(0), .int(0)], [.text("m5"), .null, .null, .int(1), .int(0)],
            ],
            numbered: [3]
        )
        #expect(texts == [
            1: RoutineText(text: "CREATE PROCEDURE đ AS SELECT 1", form: .statement), 2: RoutineText(form: .statement, gap: .notGiven),
            // The text of `n;2` is somewhere else.
            3: RoutineText(text: "CREATE PROCEDURE n AS SELECT 1", form: .statement, gap: .notGiven),
            // The right was taken away, or the module encrypted, after the list.
            4: RoutineText(form: .statement, gap: .missingRight("VIEW DEFINITION")), 5: RoutineText(form: .statement, gap: .encrypted),
        ])
    }

    // MARK: - Locks

    private let lockTimeout = DriverError.queryFailed(message: "", code: 1222)

    /// Reads `items`, of which the server waits for `locked`, and gives the
    /// parts that were asked for.
    private func parts(
        of items: [Int], atOnce size: Int, locked: Set<Int>
    ) async throws -> (asked: [[Int]], read: [Int], locked: [Int], unread: [Int]) {
        var asked: [[Int]] = [], read: [Int] = []
        let left = try await SQLServerIntrospector.readInParts(items, atOnce: size) { part in
            asked.append(part)
            if part.contains(where: locked.contains) { throw lockTimeout }
            read += part
        }
        return (asked, read.sorted(), left.locked, left.unread)
    }

    @Test func aLockedModuleCostsOnlyItself() async throws {
        let answer = try await parts(of: Array(1...6), atOnce: 4, locked: [2])
        #expect(answer.asked == [[1, 2, 3, 4], [5, 6], [1, 2], [3, 4], [1], [2]])
        #expect(answer.read == [1, 3, 4, 5, 6] && answer.locked == [2] && answer.unread.isEmpty)
    }

    @Test func triesAreCounted() async throws {
        let one = try await parts(of: Array(0..<500), atOnce: 500, locked: [0])
        #expect(one.asked.filter { $0.contains(0) }.map(\.count) == [500, 250, 125, 62, 31, 15, 7, 3, 1])
        #expect(one.locked == [0] && one.unread.isEmpty && one.read == Array(1..<500))
        let all = try await parts(of: Array(0..<2_000), atOnce: 100, locked: Set(0..<2_000))
        #expect(all.asked.count == 64 && all.read.isEmpty)
        #expect(!all.unread.isEmpty && (all.locked + all.unread).sorted() == Array(0..<2_000))
    }

    /// After the time nothing waits, which is no end of the reading.
    @Test func theWaitsOfACallAreBounded() {
        let start = ContinuousClock.now, waits = SQLServerIntrospector.LockWaits(from: start)
        #expect([0, 12, 14, 15, 60].map { waits.limit(at: start + .seconds($0)) } == [3_000, 3_000, 1_000, 0, 0])
    }

    @Test func anotherErrorEndsTheReading() async {
        await #expect(throws: DriverError.self) {
            _ = try await SQLServerIntrospector.readInParts([1, 2], atOnce: 2) { _ in throw DriverError.queryFailed(message: "", code: 8645) }
        }
    }

    /// The numbers in the last list of `sql`.
    private static func numbers(in sql: String) -> [Int64] {
        guard let list = sql.range(of: "object_id IN (", options: .backwards) else { return [] }
        return sql[list.upperBound...].prefix { $0 != ")" }.split(separator: ",").compactMap { Int64($0.drop { $0 == " " }) }
    }

    /// A server on which another session has altered the procedure 3 and not
    /// committed. It has made the procedure 7 too, and undoes that before the
    /// details are asked for. The procedure 8 is of an assembly.
    private static let serverWithALock: @Sendable (String) -> TDSStubServer.Reply? = { sql in
        if sql.contains("FROM sys.objects o") {
            guard sql.contains("READ UNCOMMITTED") else { return .lockTimeout }
            return .rows((1...8).map { (number: Int64) -> [BerryValue] in
                let type = number == 8 ? "PC" : "P"
                return [.int(number), .text("dbo"), .text("p\(number)"), .null, .null, .text(type), .text("2026-12-29"), .null, .null, .null]
            })
        }
        guard sql.contains("FROM sys.sql_modules") else { return nil }
        let asked = SQLServerRoutinesTests.numbers(in: sql)
        // The length of a text waits whatever the level is.
        if asked.contains(3) { return .lockTimeout }
        let known = asked.filter { $0 < 7 }
        if sql.contains("CONVERT(varbinary(max)") {
            return .rows(known.map { [.text("m\($0)"), .int(2), .bytes(Data([UInt8(0x30 + $0), 0])), .int(0), .null] })
        }
        return .rows(known.map { [.int($0), .int(2), .int(0), .null, .bool(true), .bool(true), .null, .null, .null] })
    }

    @Test func aLockIsPassedByAndSaid() async throws {
        try await withStubIntrospector(script: Self.serverWithALock) { introspector in
            let heard = try await statementsHeard {
                let listing = try await introspector.routines(in: .allUserSchemas)
                #expect(listing.gaps == [.missingRight("VIEW DEFINITION"), .locked])
                // `p7` has neither details nor a reason, so it is not there.
                #expect(listing.entries.map(\.id.name) == ["p1", "p2", "p3", "p4", "p5", "p6", "p8"])
                #expect(listing.serverIDs.count == 7)
                #expect(listing.entries.map(\.gap) == [nil, nil, .locked, nil, nil, nil, .otherLanguage("CLR")])
                let read = "2026-12-29/2"
                #expect(listing.entries.map(\.mark) == [read, read, nil, read, read, read, "2026-12-29/-"])

                // The list knows that `p3` is locked, so it is not asked for.
                let texts = try await introspector.routineTexts(of: listing.entries.map(\.id), in: listing)
                #expect(listing.entries.map { texts[$0.id]?.text } == ["1", "2", nil, "4", "5", "6", nil])
                #expect(texts[listing.entries[2].id]?.gap == .locked)
            }
            // Only the list, once, is read with what is not committed.
            let list = SQLServerIntrospector.modulesSQL(in: .allUserSchemas, version: nil)
            #expect(heard.filter { $0.contains("READ UNCOMMITTED") } == [SQLServerIntrospector.limited(list, to: 3_000, uncommitted: true)])
        }
    }

    /// The text is asked for behind a lock that came after the list.
    @Test func theOtherTextsAreReadBesideALock() async throws {
        let ids = (1...6).map { RoutineID(kind: .function, name: "p\($0)", database: "dbo") }
        let listing = RoutineListing(
            entries: [], gaps: [], serverIDs: Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($0.element, Int64($0.offset + 1)) })
        )
        try await withStubIntrospector(script: Self.serverWithALock) { introspector in
            let texts = try await introspector.routineTexts(of: ids, in: listing)
            #expect(ids.map { texts[$0]?.text } == ["1", "2", nil, "4", "5", "6"])
            #expect(ids.map { texts[$0]?.gap } == [nil, nil, .locked, nil, nil, nil])
        }
    }

    /// A list that cannot be read in either way is an error: an empty one
    /// would say that there are no modules.
    @Test func aListThatStaysLockedIsAnError() async throws {
        try await withStubIntrospector(script: { $0.contains("FROM sys.objects o") ? .lockTimeout : nil }) { introspector in
            let error = await #expect(throws: DriverError.self) {
                _ = try await introspector.routines(in: .allUserSchemas)
            }
            #expect(error.map { SQLServerIntrospector.isBehindLock($0) } == true)
        }
    }
}

/// Runs on every SQL Server that is set, in a database of its own.
@Suite("Modules on SQL Server", .serialized, .enabled(if: !TestServer.sqlServerFamily.isEmpty))
struct SQLServerRoutinesServerTests {
    private static let database = "bd_routines"

    private func run(_ statements: [String], on connection: SQLServerConnection) async throws {
        for sql in statements { for try await _ in connection.execute(sql) {} }
    }

    private func connect(_ server: TestServer, to database: String) async throws -> SQLServerConnection {
        try await SQLServerConnection(config: ConnectionConfig(
            driver: .sqlserver, name: server.label, host: server.host, port: server.port,
            username: server.username, password: server.password, database: database
        ))
    }

    private func withModules(_ server: TestServer, _ body: (SQLServerConnection, SQLServerIntrospector) async throws -> Void) async throws {
        let connection = try await connect(server, to: "master")
        let drops = [
            "USE master",
            """
            IF DB_ID('\(Self.database)') IS NOT NULL BEGIN
                ALTER DATABASE \(Self.database) SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
                DROP DATABASE \(Self.database);
            END
            """,
        ]
        do {
            try await run(drops + [
                "CREATE DATABASE \(Self.database)", "USE \(Self.database)", "CREATE SCHEMA sales",
                "CREATE TABLE t1 (id int, a int)", "CREATE TABLE t2 (id int, a int)", "CREATE TABLE sales.orders (id int)",
                "CREATE SYNONYM syn FOR sales.orders", "CREATE SYNONYM far FOR msdb.dbo.sysjobs",
                "CREATE PROCEDURE p_read AS SELECT id FROM t1", "CREATE PROCEDURE p_update AS UPDATE t1 SET a = 1",
                "CREATE PROCEDURE p_truncate AS TRUNCATE TABLE t1", "CREATE PROCEDURE p_call AS EXEC dbo.p_read",
                "CREATE PROCEDURE p_gone AS SELECT id FROM t2; SELECT 1 FROM dbo.not_there",
                "CREATE PROCEDURE p_text AS EXEC sp_executesql N'SELECT id FROM t1'",
                "CREATE PROCEDURE p_syn AS SELECT id FROM syn; SELECT name FROM far; SELECT name FROM msdb.dbo.sysjobs",
                "CREATE PROCEDURE p_enc WITH ENCRYPTION AS SELECT id FROM t1",
                "CREATE PROCEDURE p_num AS SELECT id FROM t1", "CREATE PROCEDURE p_num;2 AS SELECT id FROM t2",
                "CREATE PROCEDURE [odd ]] ' đ] WITH EXECUTE AS OWNER AS UPDATE t2 SET a = 1",
                "CREATE FUNCTION sales.f (@a int) RETURNS int AS BEGIN RETURN (SELECT MAX(id) FROM sales.orders) END",
                "CREATE TRIGGER tr ON t1 INSTEAD OF INSERT, DELETE AS UPDATE t2 SET a = 1",
                "CREATE TRIGGER dbtr ON DATABASE FOR DROP_TABLE AS UPDATE dbo.t2 SET a = 2",
                "CREATE USER low WITHOUT LOGIN", "GRANT EXECUTE ON SCHEMA::dbo TO low",
                "CREATE USER one WITHOUT LOGIN", "GRANT SELECT ON t1 TO one",
                "CREATE USER viewer WITHOUT LOGIN", "GRANT VIEW DEFINITION TO viewer",
            ], on: connection)
            try await body(connection, SQLServerIntrospector(connection: connection))
        } catch {
            try? await run(["REVERT"] + drops, on: connection)
            await connection.close()
            throw error
        }
        try await run(drops, on: connection)
        await connection.close()
    }

    /// `EXECUTE AS USER` gives the session the rights of that user.
    private func list(
        as user: String, _ connection: SQLServerConnection, _ introspector: SQLServerIntrospector
    ) async throws -> RoutineListing {
        try await run(["EXECUTE AS USER = '\(user)'"], on: connection)
        let listing = try await introspector.routines(in: .allUserSchemas)
        try await run(["REVERT"], on: connection)
        return listing
    }

    private func procedure(_ name: String) -> RoutineID { RoutineID(kind: .procedure, name: name, database: "dbo") }
    private let trigger = RoutineID(kind: .trigger, name: "tr", database: "dbo", table: TableRef(database: "dbo", name: "t1"))
    private let ofDatabase = RoutineID(kind: .trigger, name: "dbtr")
    private let function = RoutineID(kind: .function, name: "f", database: "sales")
    private let procedures = [
        "odd ] ' đ", "p_call", "p_enc", "p_gone", "p_num", "p_read", "p_syn", "p_text", "p_truncate", "p_update",
    ]

    @Test(arguments: TestServer.sqlServerFamily)
    func theOwnerReadsEveryTextButTheEncrypted(server: TestServer) async throws {
        try await withModules(server) { _, introspector in
            let listing = try await introspector.routines(in: .allUserSchemas)
            #expect(Set(listing.entries.map(\.id)) == Set(procedures.map(procedure) + [trigger, ofDatabase, function]))
            #expect(listing.gaps.isEmpty && listing.serverIDs.count == listing.entries.count)
            #expect(listing.entries.filter { $0.gap != nil }.map(\.id) == [procedure("p_enc")])
            let facts = Dictionary(listing.entries.map { ($0.id, $0.facts) }, uniquingKeysWith: { first, _ in first })
            #expect(facts[trigger]?.events == [.insert, .delete] && facts[trigger]?.timing == "INSTEAD OF")
            #expect(facts[procedure("odd ] ' đ")]?.runsAs == .owner("dbo") && facts[procedure("p_read")]?.runsAs == .caller)
            let changed = try #require(listing.entries.first?.changedAt)
            #expect(abs(changed.timeIntervalSinceNow) < 600)

            let texts = try await introspector.routineTexts(of: listing.entries.map(\.id), in: listing)
            #expect(texts.count == listing.entries.count && texts[procedure("p_enc")]?.gap == .encrypted)
            #expect(texts[procedure("p_read")] == RoutineText(text: "CREATE PROCEDURE p_read AS SELECT id FROM t1", form: .statement))
            #expect(texts[procedure("p_num")]?.gap == .notGiven && texts[procedure("p_num")]?.text?.contains("t1") == true)
            #expect(texts[ofDatabase]?.text?.hasPrefix("CREATE TRIGGER dbtr") == true)

            let some = try await introspector.routines(in: .schemas(["sales"]))
            #expect(Set(some.entries.map(\.id)) == [function, ofDatabase] && some.gaps == [.outsideScope(["dbo"])])
        }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func whatALoginMayNotSeeIsAGap(server: TestServer) async throws {
        try await withModules(server) { connection, introspector in
            let right = RoutineGap.missingRight("VIEW DEFINITION")
            let low = try await list(as: "low", connection, introspector)
            #expect(low.gaps == [right] && Set(low.entries.map(\.id)) == Set(procedures.map(procedure)))
            #expect(low.entries.allSatisfy { $0.gap == ($0.id.name == "p_enc" ? .encrypted : right) })
            let one = try await list(as: "one", connection, introspector)
            #expect(one.gaps == [right] && one.entries.map(\.id) == [trigger] && one.entries.first?.gap == right)
        }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func viewDefinitionOnTheDatabaseIsEnough(server: TestServer) async throws {
        try await withModules(server) { connection, introspector in
            let owner = try await introspector.routines(in: .allUserSchemas)
            let viewer = try await list(as: "viewer", connection, introspector)
            #expect(viewer.gaps.isEmpty && Set(viewer.entries.map(\.id)) == Set(owner.entries.map(\.id)))
            #expect(viewer.entries.filter { $0.gap != nil }.map(\.gap) == [.encrypted])
        }
    }

    /// Another session has altered `p_read` and not committed.
    @Test(arguments: TestServer.sqlServerFamily)
    func anUncommittedChangeHidesOnlyItsOwnModule(server: TestServer) async throws {
        try await withModules(server) { connection, introspector in
            func settings() async throws -> [[BerryValue]] {
                try await connection.readCatalog(
                    "SELECT @@LOCK_TIMEOUT, transaction_isolation_level FROM sys.dm_exec_sessions WHERE session_id = @@SPID", in: nil
                )
            }
            let before = try await introspector.routines(in: .allUserSchemas), ownSettings = try await settings()
            let other = try await connect(server, to: Self.database)
            do {
                try await run(["BEGIN TRANSACTION", "EXEC ('ALTER PROCEDURE dbo.p_read AS SELECT a FROM t1')"], on: other)
                let started = ContinuousClock.now
                let listing = try await introspector.routines(in: .allUserSchemas)
                #expect(ContinuousClock.now - started < .seconds(25))
                #expect(listing.gaps == [.locked] && Set(listing.entries.map(\.id)) == Set(before.entries.map(\.id)))
                #expect(listing.entries.filter { $0.gap == .locked }.map(\.id) == [procedure("p_read")])

                // Asked with the list from before the lock.
                let texts = try await introspector.routineTexts(of: before.entries.map(\.id), in: before)
                #expect(texts.filter { $0.value.gap == .locked }.map(\.key) == [procedure("p_read")])
                #expect(texts[procedure("p_update")]?.text?.hasPrefix("CREATE PROCEDURE p_update") == true)
                let uses = try await introspector.references(of: procedure("p_read"))
                #expect(uses.gaps == [.locked])
                #expect(try await settings() == ownSettings)
            } catch {
                await other.close()
                throw error
            }
            // Which undoes the change.
            await other.close()
            let after = try await introspector.routines(in: .allUserSchemas)
            #expect(after.gaps.isEmpty && Set(after.entries.map(\.mark)) == Set(before.entries.map(\.mark)))
        }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func theServerSaysWhatAModuleUses(server: TestServer) async throws {
        try await withModules(server) { connection, introspector in
            func use(_ name: String, in schema: String = "dbo", column: String? = nil, _ action: RoutineUse.Action, by synonym: String? = nil) -> RoutineUse {
                RoutineUse(target: .object(TableRef(database: schema, name: name)), column: column, action: action, basis: .server, synonym: synonym)
            }
            let elsewhere = RoutineUse.Target.elsewhere("msdb.dbo.sysjobs")

            #expect(try await introspector.references(of: procedure("p_update"))
                == RoutineUses(uses: [use("t1", .writes), use("t1", column: "a", .writes)], gaps: []))
            #expect(try await introspector.references(of: procedure("p_enc")).uses.contains(use("t1", column: "id", .reads)))
            #expect(try await introspector.references(of: procedure("p_truncate"))
                == RoutineUses(uses: [use("t1", .uses)], gaps: [.columnsNotResolved]))
            #expect(try await introspector.references(of: procedure("p_call"))
                == RoutineUses(uses: [RoutineUse(target: .routine(procedure("p_read")), action: .calls, basis: .server)], gaps: []))
            let gone = try await introspector.references(of: procedure("p_gone"))
            #expect(gone.gaps == [.columnsNotResolved] && gone.uses.contains(use("t2", column: "id", .reads)))
            #expect(gone.uses.contains { $0.target == .notFound("dbo.not_there") })
            let synonyms = try await introspector.references(of: procedure("p_syn")).uses
            #expect(synonyms.contains(use("orders", in: "sales", .reads, by: "dbo.syn")))
            #expect(synonyms.contains(RoutineUse(target: elsewhere, action: .reads, basis: .server, synonym: "dbo.far")))
            #expect(synonyms.contains(RoutineUse(target: elsewhere, action: .reads, basis: .server)))
            #expect(try await introspector.references(of: procedure("odd ] ' đ")).uses.contains(use("t2", column: "a", .writes)))
            #expect(try await introspector.references(of: trigger).uses.contains(use("t2", column: "a", .writes)))
            #expect(try await introspector.references(of: ofDatabase).uses.contains(use("t2", column: "a", .writes)))
            // An empty answer says nothing.
            #expect(try await introspector.references(of: procedure("p_text")) == RoutineUses(uses: [], gaps: [.notGiven]))
            // Only what the first of the two uses.
            let numbered = try await introspector.references(of: procedure("p_num"))
            #expect(numbered.gaps == [.notGiven] && numbered.uses.contains(use("t1", column: "id", .reads)), "\(numbered)")
            #expect(!numbered.uses.contains { $0.target == .object(TableRef(database: "dbo", name: "t2")) })

            let named = try #require(try await introspector.namedReferences(in: .allUserSchemas))
            #expect(named[procedure("p_read")] == RoutineUses(uses: [use("t1", .uses)], gaps: []))
            #expect(named[procedure("p_call")]?.uses.map(\.action) == [.calls])
            #expect(named[ofDatabase]?.uses == [use("t2", .uses)] && named[trigger]?.uses == [use("t2", .uses)])
            #expect(named[procedure("p_text")] == nil && named[function]?.uses == [use("orders", in: "sales", .uses)])

            try await run(["EXECUTE AS USER = 'low'"], on: connection)
            let unseen = try await introspector.references(of: procedure("p_update"))
            let refused = try await introspector.namedReferences(in: .allUserSchemas)
            try await run(["REVERT", "EXECUTE AS USER = 'viewer'"], on: connection)
            let seen = try await introspector.references(of: procedure("p_update"))
            try await run(["REVERT"], on: connection)
            #expect(unseen == RoutineUses(uses: [], gaps: [.missingRight("VIEW DEFINITION")]) && refused == nil)
            #expect(seen.uses.contains(use("t1", column: "a", .writes)) && seen.gaps.isEmpty)
        }
    }
}
