import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverMySQL

@Suite("Routines and triggers of MySQL and MariaDB")
struct MySQLRoutinesTests {
    private static let mysql = MySQLVersion("8.4.13")
    private static let mariaDB = MySQLVersion("11.8.10-MariaDB-ubu2404")
    private static let altered: Int64 = 1_766_981_414, now: Int64 = 1_766_981_500
    private static let definer = "keeper@office.example"

    /// A row of `routinesSQL(where:)`.
    private static func routine(
        _ name: String, _ type: String = "PROCEDURE", language: BerryValue = .text("SQL"), security: String = "DEFINER",
        mode: String = "", altered: Int64 = altered, length: BerryValue = .int(8)
    ) -> [BerryValue] {
        [
            .text("app"), .text(name), .text(type), language, .text(security), .text(definer), .text(mode),
            .int(altered), length, .int(now),
        ]
    }

    /// A row of `parametersSQL(where:)`.
    private static func parameter(
        _ routine: String, _ type: String, _ position: Int64, _ mode: String?, _ name: String?, _ dataType: String?
    ) -> [BerryValue] {
        func value(_ text: String?) -> BerryValue { text.map { .text($0) } ?? .null }
        return [.text("app"), .text(routine), .text(type), .int(position), value(mode), value(name), value(dataType)]
    }

    /// A row of `triggersSQL(where:)`.
    private static func trigger(
        _ name: String, on table: String = "t1", event: String = "INSERT", definer: BerryValue = .text(definer),
        length: BerryValue = .int(20)
    ) -> [BerryValue] {
        [
            .text("app"), .text(table), .text(name), .text(event), .text("BEFORE"), definer, .text("ANSI_QUOTES"),
            .decimal("1766981414.990000"), length, .int(now),
        ]
    }

    private static func entries(
        _ rows: [[BerryValue]], _ parameters: [[BerryValue]] = [], on server: MySQLVersion = mysql
    ) throws -> [RoutineEntry] {
        try MySQLIntrospector.routineEntries(from: rows, parameters: parameters, on: server)
    }

    // MARK: Statements

    /// What `body` sends to a server that answers every question with nothing
    /// but the one for its version. It runs without a server.
    private func statements(
        version: String, _ body: (MySQLIntrospector) async throws -> Void
    ) async throws -> [String] {
        let stub = try await MySQLStatementStubServer(version: version)
        let connection = try await MySQLDriverConnection(config: ConnectionConfig(
            driver: .mysql, name: "routines", host: "127.0.0.1", port: stub.port,
            username: "berry", password: "secret", database: "berry", tlsMode: .disable
        ))
        // From here on it ends every statement at once.
        try await stub.stop()
        let heard = Heard()
        var failure: (any Error)?
        do {
            let introspector = try #require(connection.introspector as? MySQLIntrospector)
            try await StatementText.$listener.withValue({ heard.add($0) }) { try await body(introspector) }
        } catch {
            failure = error
        }
        await connection.close()
        if let failure { throw failure }
        return heard.texts
    }

    private static let list = """
        SELECT ROUTINE_SCHEMA, ROUTINE_NAME, ROUTINE_TYPE, EXTERNAL_LANGUAGE, SECURITY_TYPE, DEFINER, SQL_MODE,
               UNIX_TIMESTAMP(LAST_ALTERED), LENGTH(ROUTINE_DEFINITION), UNIX_TIMESTAMP()
        FROM information_schema.ROUTINES
        WHERE ROUTINE_SCHEMA = 'app'
        """
    private static let parameters = """
        SELECT SPECIFIC_SCHEMA, SPECIFIC_NAME, ROUTINE_TYPE, ORDINAL_POSITION, PARAMETER_MODE, PARAMETER_NAME, DTD_IDENTIFIER
        FROM information_schema.PARAMETERS
        WHERE SPECIFIC_SCHEMA = 'app'
        """

    private static func triggers(where condition: String) -> String {
        """
        SELECT EVENT_OBJECT_SCHEMA, EVENT_OBJECT_TABLE, TRIGGER_NAME, CAST(EVENT_MANIPULATION AS CHAR), CAST(ACTION_TIMING AS CHAR),
               DEFINER, SQL_MODE, UNIX_TIMESTAMP(CREATED), LENGTH(ACTION_STATEMENT), UNIX_TIMESTAMP()
        FROM information_schema.TRIGGERS
        WHERE \(condition)
        """
    }

    /// Of a body only its length is asked for.
    @Test func theListAsksForNoText() async throws {
        let sent = try await statements(version: "8.4.13") { introspector in
            let listing = try await introspector.routines(in: .schemas(["app"]))
            #expect(listing.entries.isEmpty && listing.gaps == [.missingRight("SHOW_ROUTINE"), .missingRight("TRIGGER")])
        }
        #expect(sent == ["SELECT VERSION()", Self.list, Self.parameters, Self.triggers(where: "EVENT_OBJECT_SCHEMA = 'app'")]
            + ["SHOW GLOBAL VARIABLES LIKE 'partial_revokes'", "SHOW GRANTS", "SHOW DATABASES"])
    }

    /// MariaDB opens a file for each table that the condition lets through.
    @Test func mariaDBIsAskedForTriggersByTheNamesOfTables() async throws {
        let sent = try await statements(version: "10.6.28-MariaDB") { introspector in
            let listing = try await introspector.routines(in: .schemas(["app"]))
            #expect(listing.gaps == [.missingRight("SELECT ON mysql.proc"), .missingRight("TRIGGER")])
        }
        let tables = """
            SELECT TABLE_SCHEMA, TABLE_NAME FROM information_schema.TABLES
            WHERE TABLE_SCHEMA = 'app'
            """
        #expect(sent == ["SELECT VERSION()", Self.list, Self.parameters, tables, "SHOW GRANTS", "SHOW DATABASES"])

        let refs = ["b", "a", "c"].map { TableRef(database: "app", name: $0) } + [TableRef(database: "it's", name: "t")]
        let parts = MySQLIntrospector.parts(of: refs, size: 2)
        #expect(parts.map { $0.map(\.name) } == [["b", "a"], ["c"], ["t"]])
        let asked = parts.map {
            MySQLIntrospector.triggersSQL(where: MySQLIntrospector.condition($0, "EVENT_OBJECT_SCHEMA", "EVENT_OBJECT_TABLE"))
        }
        #expect(asked == [
            Self.triggers(where: "(EVENT_OBJECT_SCHEMA = 'app' AND EVENT_OBJECT_TABLE IN ('a', 'b', ''))"),
            Self.triggers(where: "(EVENT_OBJECT_SCHEMA = 'app' AND EVENT_OBJECT_TABLE = 'c')"),
            Self.triggers(where: "(EVENT_OBJECT_SCHEMA = 'it''s' AND EVENT_OBJECT_TABLE = 't')"),
        ])
        #expect(MySQLIntrospector.parts(of: []).isEmpty)
    }

    /// A routine that the list has a reason for is not asked for. An answer
    /// without a text names the right that the list would name.
    @Test func aTextComesFromTheStatementThatMakesTheRoutine() async throws {
        let hidden = RoutineID(kind: .procedure, name: "hidden", database: "app")
        let open = [
            RoutineID(kind: .procedure, name: "a`b", database: "app"), RoutineID(kind: .function, name: "f", database: "app"),
            RoutineID(kind: .trigger, name: "tr", database: "app", table: TableRef(database: "app", name: "t1")),
        ]
        let sent = try await statements(version: "8.4.13") { introspector in
            let listing = RoutineListing(
                entries: [RoutineEntry(
                    id: hidden, facts: RoutineFacts(settings: [], events: []), isRebuilt: false, gap: .missingRight("SHOW_ROUTINE")
                )],
                gaps: [], serverIDs: [:]
            )
            let texts = try await introspector.routineTexts(of: [hidden] + open, in: listing)
            #expect(texts[hidden] == RoutineText(form: .statement, gap: .missingRight("SHOW_ROUTINE")))
            #expect(open.map { texts[$0]?.gap } == ["SHOW_ROUTINE", "SHOW_ROUTINE", "TRIGGER"].map { RoutineGap.missingRight($0) })
        }
        #expect(sent.filter { $0.hasPrefix("SHOW") } == [
            "SHOW CREATE PROCEDURE `app`.`a``b`", "SHOW CREATE FUNCTION `app`.`f`", "SHOW CREATE TRIGGER `app`.`tr`",
        ])
        #expect(sent.filter { $0.contains("information_schema") }.isEmpty)
    }

    // MARK: Texts

    /// One routine that is locked or gone has its own answer, and does not end
    /// the reading of the others.
    @Test(arguments: [
        (1205, RoutineID.Kind.trigger, .locked), (1305, .procedure, nil), (1360, .trigger, nil), (1227, .trigger, .missingRight("TRIGGER")),
        (1370, .function, .missingRight(nil)), (1547, .function, .failed(code: "1547")),
    ] as [(Int32, RoutineID.Kind, RoutineGap?)])
    func anErrorOfOneRoutineIsItsReason(code: Int32, kind: RoutineID.Kind, gap: RoutineGap?) throws {
        let found = try MySQLIntrospector.gap(after: Self.failed(code, isRefusal: [1227, 1370].contains(code)), of: kind)
        #expect(found == gap)
    }

    /// The limit of the server for a statement, 3024 on MySQL and 1969 on
    /// MariaDB, says as little about the routine as a cancel or a lost
    /// connection.
    @Test(arguments: [failed(3024, isStop: true), failed(1969, isStop: true), .cancelled, .connectionLost("")])
    func anErrorThatIsNotAboutTheRoutineEndsTheQuestion(error: DriverError) {
        #expect(throws: DriverError.self) { try MySQLIntrospector.gap(after: error, of: .procedure) }
    }

    private static func failed(_ code: Int32, isRefusal: Bool = false, isStop: Bool = false) -> DriverError {
        var fields = ServerErrorFields()
        fields.isRefusal = isRefusal
        fields.isStop = isStop
        return .queryFailed(message: "", code: code, fields: fields)
    }

    /// A lock is waited for once: that of a trigger is on its table, and that
    /// of a procedure on the whole database.
    @Test func whatIsBehindALockIsNotAskedForAgain() async throws {
        func trigger(_ name: String, on table: String, in database: String = "app") -> RoutineID {
            RoutineID(kind: .trigger, name: name, database: database, table: TableRef(database: database, name: table))
        }
        func routine(_ name: String, _ kind: RoutineID.Kind = .procedure, in database: String = "app") -> RoutineID {
            RoutineID(kind: kind, name: name, database: database)
        }
        let given = RoutineText(text: "CREATE", form: .statement), locked = RoutineText(form: .statement, gap: .locked)
        let refused = RoutineText(form: .statement, gap: .missingRight("SHOW_ROUTINE"))
        let hidden = routine("hidden")
        let script: [(id: RoutineID, answer: RoutineText, isAsked: Bool)] = [
            (routine("first"), given, true), (trigger("a", on: "t1"), locked, true), (trigger("b", on: "t1"), locked, false),
            (trigger("c", on: "t2"), given, true), (routine("f", .function), locked, true), (routine("p"), locked, false),
            (trigger("d", on: "t2"), locked, false), (hidden, refused, false), (routine("p", in: "crm"), given, true),
            (trigger("a", on: "t1", in: "crm"), given, true),
        ]
        var asked: [RoutineID] = []
        let texts = try await MySQLIntrospector.read(script.map(\.id), gaps: [hidden: .missingRight("SHOW_ROUTINE")], now: { .now }) { id in
            asked.append(id)
            return script.first { $0.id == id }?.answer
        }
        #expect(asked == script.filter(\.isAsked).map(\.id))
        #expect(script.map { texts[$0.id] } == script.map(\.answer))
    }

    /// MySQL answers a SHOW CREATE however long it takes.
    @Test func whatIsBehindASlowAnswerIsLeft() async throws {
        let ids = ["quick", "slow", "refused", "next"].map { RoutineID(kind: .procedure, name: $0, database: "app") }
        let given = RoutineText(text: "CREATE", form: .statement), refused = RoutineGap.missingRight("SHOW_ROUTINE")
        var time = ContinuousClock.now, asked: [String] = []
        let texts = try await MySQLIntrospector.read(ids, gaps: [ids[2]: refused], now: { time }) { id in
            asked.append(id.name)
            time += id.name == "slow" ? .seconds(15) : .seconds(14)
            return given
        }
        #expect(asked == ["quick", "slow"])
        #expect(ids.map { texts[$0] } == [given, given, RoutineText(form: .statement, gap: refused), RoutineText(form: .statement, gap: .notReadYet)])
    }

    /// As MySQL 8.4.13 and MariaDB 11.8.10 write them, the last two as they do
    /// for a role and with `sql_quote_show_create` off.
    @Test(arguments: [
        ("CREATE DEFINER=`root`@`%` PROCEDURE `p`()\nBEGIN END", "CREATE PROCEDURE `p`()\nBEGIN END"),
        ("CREATE DEFINER=\"root\"@\"%\" PROCEDURE \"p\"()\nBEGIN END", "CREATE PROCEDURE \"p\"()\nBEGIN END"),
        ("CREATE DEFINER=`root`@`%` TRIGGER trx BEFORE INSERT ON t1 FOR EACH ROW SET @x = 1",
         "CREATE TRIGGER trx BEFORE INSERT ON t1 FOR EACH ROW SET @x = 1"),
        ("CREATE OR REPLACE DEFINER=`a``@b`@`%` AGGREGATE FUNCTION `f`(x int) RETURNS int(11)\nRETURN 1",
         "CREATE OR REPLACE AGGREGATE FUNCTION `f`(x int) RETURNS int(11)\nRETURN 1"),
        ("CREATE DEFINER=`clerks` FUNCTION `f`() RETURNS int(11)\nRETURN 1", "CREATE FUNCTION `f`() RETURNS int(11)\nRETURN 1"),
        ("CREATE DEFINER=root@localhost PROCEDURE p()\nBEGIN END", "CREATE PROCEDURE p()\nBEGIN END"),
        ("CREATE FUNCTION `f`() RETURNS int(11)\nRETURN 1", "CREATE FUNCTION `f`() RETURNS int(11)\nRETURN 1"),
    ])
    func theAccountIsNotPartOfAText(shown: String, text: String) {
        #expect(MySQLIntrospector.withoutAccount(shown) == text)
    }

    /// No text is better than one that can name an account.
    @Test(arguments: [
        "", "CREATE", "CREATE DEFINER=`root`@`%`", "CREATE DEFINER=`root`@ PROCEDURE `p`()", "CREATE DEFINER=CURRENT_USER() PROCEDURE `p`()",
        "CREATE /* x */ DEFINER=`root`@`%` PROCEDURE `p`()", "BEGIN END", "CREATE SQL SECURITY INVOKER VIEW v AS SELECT 1",
    ])
    func aStatementThatBeginsInAnotherWayIsNoText(shown: String) {
        #expect(MySQLIntrospector.withoutAccount(shown) == nil)
    }

    /// `information_schema` of MySQL 8.4.13 has `'a`, a line break and `b\'`
    /// here, and neither server has `_latin1` there.
    @Test func escapesInTheBodyAreKept() {
        let body = #"BEGIN SELECT 'a\nb\\', "it's", 'it''s', _latin1'\xe9', N'ế'; END"#
        #expect(MySQLIntrospector.withoutAccount("CREATE DEFINER=`root`@`%` PROCEDURE `odd`()\n" + body) == "CREATE PROCEDURE `odd`()\n" + body)
        // Longer than the part that is looked at, with an emoji at its end.
        let long = String(repeating: "👩‍👩‍👧 e\u{301} ", count: 2_000) + body
        #expect(MySQLIntrospector.withoutAccount("CREATE DEFINER=`root`@`%` PROCEDURE `odd`()\n" + long) == "CREATE PROCEDURE `odd`()\n" + long)
    }

    // MARK: Entries

    /// The name and the parameters are there with EXECUTE alone, the length of
    /// the body is NULL (MySQL 8.4.13 and MariaDB 10.6 and 11.8.10).
    @Test(arguments: [
        ("8.4.13", "SHOW_ROUTINE"), ("8.0.19", "SELECT"), ("5.7.44", "SELECT ON mysql.proc"), ("11.8.10-MariaDB", "SHOW CREATE ROUTINE"),
        ("10.6.28-MariaDB", "SELECT ON mysql.proc"), ("5.5.5-11.8.10-MariaDB", "SELECT ON mysql.proc"), ("8.0.11-TiDB-v8.5.0", nil),
    ] as [(String, String?)])
    func anAccountWithoutTheRightGetsNamesAndAReason(version: String, right: String?) throws {
        let entry = try #require(try Self.entries([Self.routine("p", length: .null)], on: MySQLVersion(version)).first)
        #expect(entry.id == RoutineID(kind: .procedure, name: "p", database: "app"))
        #expect(entry.gap == .missingRight(right) && entry.textBytes == nil && entry.facts.signature == "()")
        let seen = try #require(try Self.entries([Self.routine("p", length: .int(0))], on: MySQLVersion(version)).first)
        #expect(seen.gap == nil && seen.textBytes == 0)
        // The right that comes later makes the routine one to read again.
        #expect(entry.mark == "1766981414/-" && seen.mark == "1766981414/0")
    }

    @Test func anEntryHasWhatTheServerSays() throws {
        let rows = [Self.routine("p", mode: "ANSI_QUOTES,NO_BACKSLASH_ESCAPES"), Self.routine("q", security: "INVOKER")]
        let entries = try Self.entries(rows)
        let first = try #require(entries.first)
        #expect(first.facts.language == "SQL" && first.facts.runsAs == .account(Self.definer))
        #expect(first.facts.settings == ["sql_mode=ANSI_QUOTES,NO_BACKSLASH_ESCAPES"])
        #expect(first.changedAt == Date(timeIntervalSince1970: TimeInterval(Self.altered)) && !first.isRebuilt)
        #expect(entries.last?.facts.runsAs == .caller && entries.last?.facts.settings == ["sql_mode="])
        #expect(throws: DriverError.self) { try Self.entries([[.null] + Self.routine("p").dropFirst()]) }
    }

    /// The time has whole seconds: a routine that was altered in the second of
    /// the reading can be altered again and keep it.
    @Test func aChangeInTheSecondOfTheReadingHasNoMark() throws {
        for (altered, isKnown) in [(Self.now - 1, true), (Self.now, false), (Self.now + 5, false)] {
            let entry = try #require(try Self.entries([Self.routine("p", altered: altered)]).first)
            #expect((entry.mark != nil) == isKnown && entry.isRebuilt == !isKnown && entry.changedAt != nil)
        }
        #expect(MySQLIntrospector.mark(changed: "99.99", length: 1, now: "100") == "99.99/1")
        #expect(MySQLIntrospector.mark(changed: "100.01", length: 1, now: "100") == nil)
        #expect(MySQLIntrospector.mark(changed: nil, length: 1, now: "100") == nil)
        #expect(MySQLIntrospector.mark(changed: "1", length: 1, now: nil) == nil)
    }

    @Test func aSignatureHasItsResult() throws {
        let parameters = [
            Self.parameter("p", "PROCEDURE", 2, "OUT", "p_total", "decimal(10,2)"), Self.parameter("p", "PROCEDURE", 1, "IN", "p_id", "int"),
            Self.parameter("both", "FUNCTION", 1, "IN", "a b", "int"), Self.parameter("both", "FUNCTION", 0, nil, nil, "varchar(10)"),
            Self.parameter("both", "PROCEDURE", 1, "INOUT", "x", "json"),
        ]
        let entries = try Self.entries(
            [Self.routine("p"), Self.routine("both", "FUNCTION"), Self.routine("both"), Self.routine("none"), Self.routine("lost", "FUNCTION")],
            parameters
        )
        #expect(entries.map(\.facts.signature) == [
            "(IN p_id int, OUT p_total decimal(10,2))", "(`a b` int) RETURNS varchar(10)", "(INOUT x json)", "()", nil,
        ])
        #expect(MySQLIntrospector.signature([Self.parameter("p", "PROCEDURE", 1, "IN", "a", nil)], isFunction: false) == nil)
    }

    /// Both rows of a package are one entry, by that of its body.
    @Test func aPackageOfMariaDBHasNoTextAndNoFalseReason() throws {
        let rows = [
            Self.routine("pk", "PACKAGE", language: .null), Self.routine("pk", "PACKAGE BODY", language: .null, altered: Self.altered + 7),
            Self.routine("same", "PACKAGE", language: .null), Self.routine("same", "FUNCTION", language: .null),
        ]
        let entries = try Self.entries(rows, [Self.parameter("same", "FUNCTION", 0, nil, nil, "int(11)")], on: Self.mariaDB)
        #expect(entries.map(\.id.name) == ["same", "pk"] && entries.map(\.gap) == [nil, .notSupported])
        #expect(entries.last?.facts.signature == nil && entries.last?.mark == "1766981421/8")
        // The package that is left out is a gap of the list.
        #expect(try MySQLIntrospector.leavesOneOut(rows))
        #expect(try !MySQLIntrospector.leavesOneOut(Array(rows.prefix(2)) + [Self.routine("pk")]))
        // Nor is a right named that would not change it.
        #expect(try Self.entries([Self.routine("pk", "PACKAGE", length: .null)], on: Self.mariaDB).map(\.gap) == [.notSupported])
    }

    /// The server has its text as it has that of any other.
    @Test func aRoutineInAnotherLanguageSaysWhich() throws {
        let js = BerryValue.text("JAVASCRIPT")
        let rows = [Self.routine("js", language: js), Self.routine("hidden", language: js, length: .null), Self.routine("sql", language: .null)]
        let entries = try Self.entries(rows)
        #expect(entries.map(\.gap) == [nil, .missingRight("SHOW_ROUTINE"), nil])
        #expect(entries.map(\.facts.language) == ["JAVASCRIPT", "JAVASCRIPT", "SQL"])
    }

    /// The server tells the two names apart, and a `String` does not.
    @Test func aNameThatEqualsAnotherIsAGapOfTheList() throws {
        let rows = [Self.routine("caf\u{E9}"), Self.routine("cafe\u{301}")]
        #expect(try Self.entries(rows).count == 1)
        #expect(try MySQLIntrospector.leavesOneOut(rows))
        #expect(try !MySQLIntrospector.leavesOneOut([Self.routine("a"), Self.routine("a", "FUNCTION")]))
    }

    @Test func aTriggerIsListedOnceWithItsTable() throws {
        let entries = try MySQLIntrospector.triggerEntries(from: [
            Self.trigger("audit", event: "DELETE"), Self.trigger("audit", event: "INSERT"), Self.trigger("other", on: "t2", event: "TRUNCATE"),
        ])
        #expect(entries.map(\.id) == [("audit", "t1"), ("other", "t2")].map { name, table in
            RoutineID(kind: .trigger, name: name, database: "app", table: TableRef(database: "app", name: table))
        })
        let first = try #require(entries.first)
        #expect(first.facts.events == [.insert, .delete] && first.facts.timing == "BEFORE" && entries.last?.facts.events == [])
        #expect(first.facts.settings == ["sql_mode=ANSI_QUOTES"] && first.facts.runsAs == .account(Self.definer))
        #expect(first.mark == "1766981414.990000/20" && first.gap == nil && first.facts.isDisabled == nil)
    }

    /// MariaDB lists it to an account that may write rows of the table.
    @Test func aTriggerWithoutItsBodyNamesTheRight() throws {
        let entry = try #require(try MySQLIntrospector.triggerEntries(from: [Self.trigger("audit", definer: .null, length: .null)]).first)
        #expect(entry.gap == .missingRight("TRIGGER") && entry.facts.runsAs == nil && entry.textBytes == nil)
    }

    // MARK: What is not listed

    private static func gaps(_ grants: [String], in names: [String]? = ["app"], on version: String = "8.4.13") -> [RoutineGap] {
        var rights = MySQLAccountRights(version: version)
        for grant in grants { rights.readGrant(grant) }
        return MySQLIntrospector.listGaps(of: rights, in: names, on: MySQLVersion(version))
    }

    @Test func missingTriggersAreSaidOnceForTheList() {
        for version in ["8.4.13", "11.8.10-MariaDB"] {
            #expect(Self.gaps(["GRANT SELECT, INSERT ON *.* TO `low`@`%`"], on: version) == [.missingRight("TRIGGER")])
            #expect(Self.gaps(["GRANT SELECT, TRIGGER ON *.* TO `low`@`%`"], in: nil, on: version).isEmpty)
        }
    }

    /// A right to one routine, or to read the tables of the database, does not
    /// list the others.
    @Test func anAccountThatMayNotSeeEveryRoutineIsTold() {
        let some = [
            "GRANT TRIGGER ON *.* TO `low`@`%`", "GRANT SELECT ON `app`.* TO `low`@`%`", "GRANT EXECUTE ON PROCEDURE `app`.`p1` TO `low`@`%`",
            "GRANT `EXECUTE ON *.*`@`%` TO `low`@`%`",
        ]
        #expect(Self.gaps(some) == [.missingRight("SHOW_ROUTINE")])
        #expect(Self.gaps(some, on: "11.8.10-MariaDB") == [.missingRight("SHOW CREATE ROUTINE")])
        #expect(Self.gaps([]) == [.missingRight("SHOW_ROUTINE"), .missingRight("TRIGGER")])
    }

    @Test(arguments: ["SELECT", "SHOW_ROUTINE", "EXECUTE", "CREATE ROUTINE", "ALTER ROUTINE", "ALL PRIVILEGES"])
    func globalSelectSeesEveryRoutine(privilege: String) {
        #expect(Self.gaps(["GRANT \(privilege) ON *.* TO `low`@`%`", "GRANT TRIGGER ON *.* TO `low`@`%`"], in: nil).isEmpty)
    }

    /// Nothing of a database is missing for an account with a right to all of
    /// its routines and triggers.
    @Test(arguments: ["8.4.13", "11.8.10-MariaDB"])
    func aRightToTheWholeDatabaseListsAllOfIt(version: String) {
        let all = ["GRANT USAGE ON *.* TO `low`@`%`", "GRANT ALL PRIVILEGES ON `app`.* TO `low`@`%` WITH GRANT OPTION"]
        #expect(Self.gaps(all, on: version).isEmpty)
        #expect(Self.gaps(all, in: ["app", "crm"], on: version).count == 2 && Self.gaps(all, in: nil, on: version).count == 2)
        #expect(Self.gaps(["GRANT EXECUTE ON \"app\".* TO \"low\"@\"%\""], on: version) == [.missingRight("TRIGGER")])
        // Of the account and of its role, as MariaDB lists them.
        #expect(Self.gaps(["GRANT ALTER ROUTINE ON `app`.* TO `low`@`%`", "GRANT TRIGGER ON `app`.* TO `clerks`"], on: version).isEmpty)
    }

    /// As MySQL 8.4.13 answers with `partial_revokes` on.
    @Test func aPrivilegeThatWasTakenBackForOneDatabaseDoesNotCountThere() {
        let grants = [
            "GRANT SELECT, TRIGGER ON *.* TO `low`@`%`", "GRANT EXECUTE ON `app`.* TO `low`@`%`", "REVOKE TRIGGER ON `app`.* FROM `low`@`%`",
            "GRANT SELECT, TRIGGER ON `app`.`t1` TO `low`@`%`",
        ]
        #expect(Self.gaps(grants) == [.missingRight("TRIGGER")] && Self.gaps(grants, in: nil) == [.missingRight("TRIGGER")])
        #expect(Self.gaps(grants, in: ["crm"]).isEmpty)
        // One that is not understood leaves no privilege on the server.
        #expect(Self.gaps(["GRANT SELECT, TRIGGER ON *.* TO `low`@`%`", "REVOKE something else"], in: ["crm"]).count == 2)
    }

    @Test func theDatabasesThatWereNotReadAreNamed() {
        #expect(MySQLIntrospector.unread(["app", "App", "crm"], read: ["app"]) == ["App", "crm"])
        #expect(MySQLIntrospector.unread(["app", "crm"], read: ["App"]) == ["crm"])
        #expect(MySQLIntrospector.unread(["app"], read: ["app"]).isEmpty)
    }

    /// A connection with a database reads that one alone, and is asked for it
    /// once at most.
    @Test func theDatabaseOfTheConnectionIsTheScope() async throws {
        let sent = try await statements(version: "8.4.13") { _ = try await $0.routines(in: .allUserSchemas) }
        #expect(sent.contains { $0.hasSuffix("WHERE ROUTINE_SCHEMA = 'berry'") } && sent.last == "SHOW DATABASES")
        #expect(sent.filter { $0 == "SELECT DATABASE()" }.count <= 1)
    }
}

/// Runs on every MySQL and MariaDB server that is set; skipped when none is.
@Suite("Routines and triggers on a server", .serialized, .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct MySQLRoutinesServerTests {
    private static let database = "bd_routines", runner = "bd_routines_run", stranger = "bd_routines_none"
    private static let holder = "bd_routines_all", member = "bd_routines_member", role = "bd_routines_role"
    private static let scope = SchemaScope.schemas([database])
    private static let odd = #"BEGIN SELECT 'a\nb\\', "it's", 'it''s', _latin1'\xe9', N'ế'; END"#

    private func connect(_ server: TestServer, as user: String? = nil) async throws -> MySQLDriverConnection {
        try await MySQLDriverConnection(config: ConnectionConfig(
            driver: .mysql, name: "routines", host: server.host, port: server.port,
            username: user ?? server.username, password: user == nil ? server.password : "berrypass",
            database: user == nil ? server.database : Self.database
        ))
    }

    private func read(
        _ server: TestServer, as user: String? = nil
    ) async throws -> (listing: RoutineListing, texts: [RoutineID: RoutineText]) {
        let connection = try await connect(server, as: user)
        do {
            let reader = try #require(connection.introspector as? any RoutineReading)
            let listing = try await reader.routines(in: Self.scope)
            let gone = RoutineID(kind: .function, name: "gone", database: Self.database)
            let texts = try await reader.routineTexts(of: listing.entries.map(\.id) + [gone], in: listing)
            #expect(texts[gone] == nil && texts.count == listing.entries.count)
            await connection.close()
            return (listing, texts)
        } catch {
            await connection.close()
            throw error
        }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func whatAnAccountMayReadIsReadAndTheRestHasAReason(server: TestServer) async throws {
        let owner = try await connect(server)
        func exec(_ statements: [String]) async throws {
            for sql in statements { _ = try await owner.queryAll(sql) }
        }
        let isMariaDB = server.label.contains("MARIADB")
        let accounts = [Self.runner, Self.stranger, Self.holder, Self.member]
        let drops = ["DROP DATABASE IF EXISTS \(Self.database)"] + accounts.map { "DROP USER IF EXISTS \($0)" } + ["DROP ROLE IF EXISTS \(Self.role)"]
        do {
            try await exec(drops + [
                "CREATE DATABASE \(Self.database)", "USE \(Self.database)", "CREATE TABLE t1 (a int)",
                "CREATE PROCEDURE odd(IN `x y` varchar(20), OUT z decimal(10,2)) COMMENT 'it''s'\n\(Self.odd)",
                "CREATE FUNCTION f(a int) RETURNS varchar(10) DETERMINISTIC SQL SECURITY INVOKER RETURN 'é'",
                "CREATE TRIGGER tr BEFORE INSERT ON t1 FOR EACH ROW SET @x = 'a\\\\'",
            ] + accounts.map { "CREATE USER \($0) IDENTIFIED BY 'berrypass'" } + [
                "GRANT EXECUTE ON \(Self.database).* TO \(Self.runner)", "GRANT SELECT ON \(Self.database).t1 TO \(Self.stranger)",
                "GRANT ALL ON \(Self.database).* TO \(Self.holder)", "CREATE ROLE \(Self.role)",
                "GRANT EXECUTE, TRIGGER ON \(Self.database).* TO \(Self.role)", "GRANT \(Self.role) TO \(Self.member)",
                "SET DEFAULT ROLE \(Self.role) \(isMariaDB ? "FOR" : "TO") \(Self.member)",
            ])
            let (listing, texts) = try await read(server)
            let odd = RoutineID(kind: .procedure, name: "odd", database: Self.database)
            let function = RoutineID(kind: .function, name: "f", database: Self.database)
            let trigger = RoutineID(
                kind: .trigger, name: "tr", database: Self.database, table: TableRef(database: Self.database, name: "t1")
            )
            let entries = Dictionary(listing.entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            #expect(Set(entries.keys) == [odd, function, trigger] && listing.entries.count == 3)
            #expect(listing.gaps.filter { if case .missingRight = $0 { true } else { false } }.isEmpty)
            #expect(entries[odd]?.facts.signature == "(IN `x y` varchar(20), OUT z decimal(10,2))")
            #expect(entries[function]?.facts.signature?.hasSuffix(" RETURNS varchar(10)") == true)
            #expect(entries[function]?.facts.runsAs == .caller && entries[trigger]?.facts.events == [.insert])
            guard case .account? = entries[odd]?.facts.runsAs else { throw ConformanceFailure("no definer") }
            #expect(entries.values.filter { $0.gap != nil || $0.changedAt == nil || $0.facts.settings.isEmpty }.isEmpty)
            #expect(texts[odd]?.text?.hasPrefix("CREATE PROCEDURE ") == true && texts[odd]?.text?.hasSuffix("\n" + Self.odd) == true)
            #expect(texts[trigger]?.text?.hasPrefix("CREATE TRIGGER ") == true && texts[trigger]?.text?.hasSuffix(#"SET @x = 'a\\'"#) == true)
            #expect(texts.values.filter { $0.text == nil || $0.form != .statement }.isEmpty)

            let limited = try await read(server, as: Self.runner)
            #expect(Set(limited.listing.entries.map(\.id)) == [odd, function] && limited.listing.gaps.contains(.missingRight("TRIGGER")))
            #expect(limited.listing.entries.filter { $0.facts.signature == nil || $0.gap == nil }.isEmpty)
            let others = limited.texts.values.filter { if case .missingRight? = $0.gap { $0.text != nil } else { true } }
            #expect(others.isEmpty)

            // MariaDB from 13 on does not tell such an account what it is
            // denied, which is a gap without a name.
            for account in [Self.holder, Self.member] {
                let whole = try await read(server, as: account).listing
                #expect(Set(whole.entries.map(\.id)) == [odd, function, trigger], "\(account)")
                let named = whole.gaps.filter { if case .missingRight(_?) = $0 { true } else { false } }
                #expect(named.isEmpty, "\(account)")
            }

            let none = try await read(server, as: Self.stranger).listing
            #expect(none.entries.isEmpty && none.gaps.filter { if case .missingRight = $0 { true } else { false } }.count == 2)
        } catch {
            try? await exec(drops)
            await owner.close()
            throw error
        }
        try await exec(drops)
        await owner.close()
    }
}
