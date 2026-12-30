import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

@Suite("Cell input")
struct CellInputTests {
    private static let kinds: [(String, DriverID, String)] = [
        ("boolean", .postgres, "boolean"), ("bit", .sqlserver, "boolean"), ("bit(1)", .postgres, "text"), ("bit(1)", .mysql, "text"),
        ("date", .postgres, "2025-01-31"), ("date", .mysql, "2025-01-31"), ("time(3) without time zone", .postgres, "14:30:00"),
        ("time(6)", .mysql, "14:30:00"), ("time with time zone", .postgres, "14:30:00+07:00"),
        ("timestamp(3) without time zone", .postgres, "2025-01-31 14:30:00"),
        ("timestamp with time zone", .postgres, "2025-01-31 14:30:00+07:00"), ("datetime(6)", .mysql, "2025-01-31 14:30:00"),
        ("smalldatetime", .sqlserver, "2025-01-31 14:30"), ("datetimeoffset(7)", .sqlserver, "2025-01-31 14:30:00+07:00"),
        ("timestamp", .sqlserver, "text"), ("set('a','b')", .mysql, "text"), ("character varying(20)", .postgres, "text"),
        ("text", .postgres, "text"), ("date[]", .postgres, "text"), ("integer[]", .postgres, "text"), ("mood", .postgres, "text"),
        ("interval", .postgres, "text"), ("boolean", .sqlite, "text"), ("date", .libsql, "text"), ("INTEGER", .sqlite, "text"),
        ("money", .postgres, "number"), ("money", .sqlserver, "number"), ("year", .mysql, "number"), ("integer", .postgres, "number"),
    ]

    @Test(arguments: kinds)
    func followsTheColumn(type: String, driver: DriverID, expected: String) {
        let kind = switch CellInput(catalogType: type, driver: driver) {
        case .text: "text"
        case .boolean: "boolean"
        case .number: "number"
        case .temporal(let column): column.example
        case .choice: "choice"
        }
        #expect(kind == expected)
    }

    @Test func anUnknownColumnIsText() {
        #expect(CellInput(catalogType: nil, driver: .postgres) == .text)
        #expect(CellInput(catalogType: "boolean", driver: nil) == .text)
        #expect(CellInput(catalogType: "public.mood", driver: .postgres, values: ["sad", "ok"]) == .choice(["sad", "ok"]))
    }

    /// The type as `information_schema` writes it.
    @Test(arguments: [
        ("enum('b','a','it''s','x,y','')", ["b", "a", "it's", "x,y", ""]),
        (#"enum('a\\b','\n','\r\n','\0','\\''')"#, [#"a\b"#, "\n", "\r\n", "\0", #"\'"#]),
        ("enum('a'", nil), ("enum(a)", nil), (#"enum('a\')"#, nil),
    ] as [(String, [String]?)])
    func theValuesOfAnEnum(type: String, values: [String]?) {
        #expect(CellInput(catalogType: type, driver: .mysql) == values.map(CellInput.choice) ?? .text)
    }

    // MARK: What is sent

    private enum Sent: Equatable {
        case text(String), null, refused(CellInput.Refusal)
    }

    private func entered(_ text: String, _ type: String, _ driver: DriverID, isNullable: Bool = true, values: [String]? = nil) -> Sent {
        do {
            let input = ColumnInput(catalogType: type, driver: driver, values: values, isNullable: isNullable)
            return try input.entered(text).map(Sent.text) ?? .null
        } catch {
            return .refused(error)
        }
    }

    /// What servers read by the language or the date order of the login, the
    /// time zone of the session or the SQL mode is sent in one form or refused.
    @Test(arguments: EnteredValues.all)
    func isSentInOneForm(values: EnteredValues) {
        for (text, sent) in values.sent {
            #expect(entered(text, values.type, values.driver) == .text(sent), "\(text)")
            // What was staged is shown, and can be edited again.
            #expect(entered(sent, values.type, values.driver) == .text(sent), "\(sent)")
        }
        for text in values.refused {
            guard case .refused = entered(text, values.type, values.driver) else {
                Issue.record("\(text) is taken")
                continue
            }
        }
        if case .temporal(let column) = CellInput(catalogType: values.type, driver: values.driver) {
            guard case .text = entered(column.example, values.type, values.driver) else {
                Issue.record("\(column.example) is refused")
                return
            }
        }
    }

    @Test func otherColumnsTakeTheTextAsItIs() {
        #expect(entered("NOW", "timestamp with time zone", .postgres) == .text("now"))
        for text in [" 3/4/24 ", ""] { #expect(entered(text, "text", .postgres) == .text(text)) }
        for type in ["integer", "date"] {
            for text in ["", "3/4/24"] { #expect(entered(text, type, .sqlite) == .text(text)) }
        }
        #expect(entered("", "varchar(9)", .mysql) == .text("") && entered("", "bytea", .postgres) == .text(""))
        #expect(entered("", "enum('a','')", .mysql) == .text("") && entered(" ", "mood", .postgres, values: [" "]) == .text(" "))
    }

    @Test func aRefusalSaysWhatTheColumnKeeps() {
        let refusals: [(String, String, DriverID, CellInput.Refusal)] = [
            ("2024-03-04 10:00:00.5", "datetime", .mysql, .tooPrecise(0)), ("1.239", "decimal(5,2)", .sqlserver, .tooPrecise(2)),
            ("10:00:00.12", "time(1) without time zone", .postgres, .tooPrecise(1)), ("1.5", "integer", .postgres, .notWhole),
            ("2024-03-04 10:00:00.999", "datetime", .sqlserver, .betweenTicks),
            ("2024-03-04 10:00:45", "smalldatetime", .sqlserver, .tooPreciseForMinutes),
            ("839:00:00", "time", .mysql, .outOfRange("-838:59:59", "838:59:59")),
            ("1970-01-01", "timestamp", .mysql, .outOfRange("1970-01-02", "2038-01-18")),
            ("maybe", "boolean", .postgres, .notBoolean), ("2", "enum('a','b')", .mysql, .notListed),
            ("1,5", "money", .sqlserver, .noNumber), ("3/4/2024", "date", .postgres, .notTemporal(example: "2025-01-31")),
        ]
        for (text, type, driver, refusal) in refusals {
            #expect(entered(text, type, driver) == .refused(refusal), "\(text) in \(type)")
        }
        #expect(entered("OK", "mood", .postgres, values: ["ok"]) == .refused(.notListed))
    }

    /// SQL Server has 1900-01-01 and 0 for an empty text, and MySQL without
    /// strict mode a zero date.
    @Test(arguments: [
        ("date", .postgres), ("date", .mysql), ("date", .sqlserver), ("time without time zone", .postgres), ("time", .mysql),
        ("time(7)", .sqlserver), ("timestamp with time zone", .postgres), ("timestamp without time zone", .postgres),
        ("timestamp", .mysql), ("datetime", .mysql), ("datetime", .sqlserver), ("smalldatetime", .sqlserver),
        ("datetime2(7)", .sqlserver), ("datetimeoffset(7)", .sqlserver), ("integer", .postgres), ("decimal(5,2)", .mysql),
        ("money", .sqlserver), ("float", .sqlserver), ("year", .mysql), ("boolean", .postgres), ("bit", .sqlserver), ("bit(4)", .mysql),
        ("uuid", .postgres), ("uniqueidentifier", .sqlserver), ("json", .mysql), ("enum('a','b')", .mysql),
    ] as [(String, DriverID)])
    func anEmptiedValueIsNull(type: String, driver: DriverID) {
        #expect(entered("", type, driver) == .null)
        #expect(entered("", type, driver, isNullable: false) == .refused(.empty))
    }

    @Test func aServerKeepsJSONAsTextOrNot() {
        func isStoredAnew(_ type: String, _ driver: DriverID) -> Bool {
            ColumnInput(catalogType: type, driver: driver, isNullable: true).isJSONStoredAnew
        }
        #expect(isStoredAnew("jsonb", .postgres) && isStoredAnew("json", .mysql))
        #expect(!isStoredAnew("json", .postgres) && !isStoredAnew("text", .postgres) && !isStoredAnew("json", .sqlite))
    }

    private func inputs(
        of columns: [(name: String, type: String)], types: Result<[String: ColumnValueType], DriverError> = .success([:]),
        checks: Result<[String], DriverError> = .success([]), switchedOff: [String] = [], offersValues: Bool = true
    ) async throws -> (byName: [String: ColumnInput], isComplete: Bool) {
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: .sqlserver, name: "types"),
            connection: TypesConnection(types: types, checks: checks.map { conditions in
                conditions.map { TableCheck(name: nil, condition: $0) }
                    + switchedOff.map { TableCheck(name: nil, condition: $0, extras: ["NOCHECK CONSTRAINT"]) }
            }), capabilities: Capabilities(), dialect: TestSQLDialect(),
            driverDisplayName: "Test", tunnel: nil, recordHistory: false
        )
        return try await SchemaCatalog(session: session).columnInputs(of: TableDetail(
            ref: TableRef(name: "t"), columns: columns.map {
                ColumnInfo(name: $0.name, declaredType: $0.type, isNullable: true, defaultValue: nil, isPrimaryKey: false)
            }, indexes: [], foreignKeys: []
        ), offersValues: offersValues)
    }

    /// No check keeps back what the server may take.
    @Test func anotherValueCanStillBeTyped() async throws {
        let byName = try await inputs(
            of: [("State", "varchar(20)"), ("n", "int"), ("on", "bit"), ("day", "date"), ("b", "varbinary(9)")],
            checks: .success(["([state]='open' OR [state]='new')", "([n]=(300) OR [n]=(2.5) OR [n]=(1))", "([on]=(1))", "([day]='2024-01-01')", "([b]='x')"])
        ).byName
        let state = try #require(byName["state"]), number = try #require(byName["n"])
        #expect(state.offered == ["new", "open"] && state.input == .text)
        #expect(try state.entered("other") == "other" && state.entered("") == "")
        // The type of the column still decides.
        #expect(number.offered == ["1", "300"] && number.input.isNumber)
        #expect(try number.entered("7") == "7" && number.entered("") == nil)
        #expect(throws: CellInput.Refusal.notWhole) { try number.entered("2.5") }
        #expect(byName["on"]?.input == .boolean)
        for name in ["on", "day", "b"] { #expect(byName[name]?.offered == [], "\(name)") }
    }

    @Test func severalChecksOfferWhatAllOfThemList() async throws {
        let checks = ["([a]='z' OR [a]='y' OR [a]='x')", "(len([a])<(5))", "([a]='w' OR [a]='y' OR [a]='z')", "([b]='x')", "([b]='y')", "([b]='x')"]
        let byName = try await inputs(of: [("a", "varchar(9)"), ("b", "varchar(9)")], checks: .success(checks)).byName
        #expect(byName["a"]?.offered == ["y", "z"] && byName["b"]?.offered == [])
        // Which of the two the check is about cannot be told.
        let twins = try await inputs(of: [("a", "varchar(9)"), ("A", "varchar(9)")], checks: .success(checks)).byName
        #expect(twins["a"]?.offered == [])
    }

    /// Such as the one that a longer list has replaced.
    @Test func aCheckThatIsOffTakesNoValueAway() async throws {
        let off = ["([a]='open' OR [a]='new')", "([b]='x')"]
        let byName = try await inputs(
            of: [("a", "varchar(9)"), ("b", "varchar(9)")], checks: .success(["([a]='closed' OR [a]='open' OR [a]='new')"]), switchedOff: off
        ).byName
        #expect(byName["a"]?.offered == ["new", "open", "closed"] && byName["b"]?.offered == [])
    }

    /// Two checks can write one value in two ways.
    @Test func aValueInTwoSpellingsIsInBothLists() async throws {
        let checks = ["([n]=(2) OR [n]=(1))", "([n]=(3.0) OR [n]=(1.0))", "([a]='Open' OR [a]='New')", "([a]='new')"]
        let byName = try await inputs(of: [("n", "decimal(5,2)"), ("a", "varchar(9)")], checks: .success(checks)).byName
        #expect(byName["n"]?.offered == ["1"] && byName["a"]?.offered == ["New"])
    }

    @Test func theBlanksThatFillUpAValueAreNoPartOfIt() async throws {
        let checks = ["([a]='open  ' OR [a]='new' OR [a]='open')", "([a]='open' OR [a]='x')", "([b]='x ' OR [b]='x')"]
        let byName = try await inputs(of: [("a", "char(6)"), ("b", "varchar(6)")], checks: .success(checks)).byName
        #expect(byName["a"]?.offered == ["open"] && byName["a"]?.isBlankFilled == true)
        #expect(byName["b"]?.offered == ["x", "x "] && byName["b"]?.isBlankFilled == false)
        #expect(ColumnInput(catalogType: "character(6)", driver: .postgres, isNullable: true).isBlankFilled)
        #expect(!ColumnInput(catalogType: "character varying(6)", driver: .postgres, isNullable: true).isBlankFilled)
        #expect(!ColumnInput(catalogType: "CHAR(6)", driver: .sqlite, isNullable: true).isBlankFilled)
    }

    @Test func theChecksAreNotReadWhereNothingIsEntered() async throws {
        let moved = DriverError.databaseChanged(expected: "a", current: "b")
        let read = try await inputs(of: [("a", "varchar(9)")], checks: .failure(moved), offersValues: false)
        #expect(read.isComplete && read.byName["a"]?.offered == [])
    }

    /// Whether the server refused them or the wait was given up. A connection
    /// that is in another database says nothing about the columns either.
    @Test func withoutTheChecksTheInputsAreWhole() async throws {
        for error in [DriverError.queryFailed(message: "denied", code: 229), .cancelled] {
            let read = try await inputs(of: [("a", "varchar(9)")], checks: .failure(error))
            #expect(read.isComplete && read.byName["a"]?.offered == [])
        }
        let moved = DriverError.databaseChanged(expected: "a", current: "b")
        await #expect(throws: DriverError.self) { _ = try await inputs(of: [("a", "varchar(9)")], checks: .failure(moved)) }
    }

    /// Without the types behind the names the rest of what is known is used,
    /// and the caller is told. A read that was given up is done again.
    @Test func aFailureToReadTheTypesIsNotLost() async throws {
        let columns = [(name: "At", type: "datetime2")]
        let whole = try await inputs(of: columns, types: .success(["At": ColumnValueType(name: "datetime2(0)")]))
        #expect(whole.isComplete && whole.byName["at"]?.type == "datetime2(0)")
        let partial = try await inputs(of: columns, types: .failure(.queryFailed(message: "denied", code: 229)))
        #expect(!partial.isComplete && partial.byName["at"]?.type == "datetime2")
        await #expect(throws: DriverError.self) { _ = try await inputs(of: columns, types: .failure(.cancelled)) }
    }

    // MARK: Numbers

    @Test(arguments: [
        ("smallint", .postgres, ["-32768", "32767", "+5", "007"], ["-32769", "32768", "1.5", "1.0", "0.0", "1e2", "", "x"]),
        ("integer", .postgres, ["2147483647"], ["2147483648", "NaN"]),
        ("bigint", .postgres, ["-9223372036854775808", "9223372036854775807"], ["9223372036854775808", "1e400"]),
        ("bigint(20) unsigned", .mysql, ["18446744073709551615", "0"], ["18446744073709551616", "-1"]),
        ("tinyint(1)", .mysql, ["-128", "5"], ["128"]), ("tinyint", .sqlserver, ["255"], ["-1", "256"]),
        ("mediumint", .mysql, ["8388607"], ["8388608"]), ("int(10) unsigned zerofill", .mysql, ["4294967295"], ["-1"]),
        ("numeric(5,2)", .postgres, ["999.99", "-999.990", "NaN", "1e2", "0e-300", "1200e-2"], [
            "999.994", "1e-300", "1e400", "1000", "1--", "abc", "1e-9223372036854775808", "0.1e-9223372036854775807", "1e9223372036854775807",
            "1e-99999999999999999999999", "1e99999999999999999999999", "0.1e1000", ".",
        ]),
        ("numeric(2,5)", .postgres, ["0.00099", "-9.9e-4"], ["0.001", "0.000991"]),
        ("decimal(65,30)", .mysql, [String(repeating: "9", count: 35) + ".5"], ["1" + String(repeating: "0", count: 35), "1e36"]),
        ("numeric(50,0)", .postgres, ["-" + String(repeating: "9", count: 50), "1e49"], ["1e50"]),
        ("decimal(5,2) unsigned", .mysql, ["0", "1.23"], ["-1", "1.239", "NaN"]), ("numeric(3,-2)", .postgres, ["1200"], ["1250", "100000"]),
        ("numeric", .postgres, ["1e400", "Infinity", String(repeating: "9", count: 60), "1e-16383"], ["x", "1e-16384", "1e131072", "1e-9223372036854775808"]),
        ("real", .postgres, ["1e38", "-Infinity"], ["1e39", "1e-50"]), ("double precision", .postgres, ["1e308", "0.0"], ["1e309", "1e-400"]),
        ("float", .mysql, ["1e38"], ["1e39"]), ("float", .sqlserver, ["1e308"], ["1e309", "NaN"]),
        ("double unsigned", .mysql, ["0", "-0", "1.5"], ["-1.5"]),
        // The second one is 1.23 as the driver reads it.
        ("float(5,2)", .mysql, ["999.99", "1.2300000190734863"], ["1000", "1.231", "999.995"]), ("double(5,2)", .mysql, ["1.23"], ["1.231"]),
        ("smallmoney", .sqlserver, ["214748.3647", "-214748.3648"], ["214748.3648"]), ("year", .mysql, ["1901", "2155"], ["24", "0", "2156"]),
    ] as [(String, DriverID, [String], [String])])
    func numbersAreCheckedAgainstTheType(type: String, driver: DriverID, good: [String], bad: [String]) throws {
        let limit = try #require(NumberLimit(catalogType: type, driver: driver))
        for text in good { #expect(limit.refusal(of: text) == nil, "\(text) in \(type)") }
        for text in bad { #expect(limit.refusal(of: text) != nil, "\(text) in \(type)") }
    }

    @Test func aNumberOutsideNamesTheRange() {
        let limit = NumberLimit(catalogType: "smallint", driver: .postgres)
        #expect(limit?.refusal(of: "40000") == .outOfRange("-32768", "32767"))
        #expect(limit?.refusal(of: "4.5") == .notWhole)
        let ranges: [(String, CellInput.Refusal)] = [
            ("numeric(5,2)", .outOfRange("-999.99", "999.99")), ("numeric(3,-2)", .outOfRange("-99900", "99900")),
            ("numeric(2,3)", .outOfRange("-0.099", "0.099")), ("numeric(2,0)", .outOfRange("-99", "99")), ("numeric(60,2)", .tooLarge),
        ]
        for (type, refusal) in ranges { #expect(NumberLimit(catalogType: type, driver: .postgres)?.refusal(of: "1e60") == refusal) }
    }

    // MARK: Dates

    @Test func anotherDayKeepsTheTime() {
        func set(_ text: String) -> String? { CellInput.setting(year: 2025, month: 1, day: 9, in: text) }
        #expect(set("2024-12-31T23:59:58.123456") == "2025-01-09T23:59:58.123456")
        #expect(set("2024-12-31 23:59:58.1234567 +07:00") == "2025-01-09 23:59:58.1234567 +07:00")
        #expect(set("2024-12-31") == "2025-01-09")
        #expect(set("") == "2025-01-09")
        for text in ["infinity", "March 4, 2024", "0044-03-15 BC"] { #expect(set(text) == "2025-01-09") }
        // No day can be read in these.
        #expect(set("2024-01-0T10:00:00.123") == "2025-01-09T10:00:00.123")
        #expect(set("T10:00") == "2025-01-09T10:00")
        #expect(set("2024-01-0 10") == "2025-01-09 10" && set("2024-01-0T1") == "2025-01-09T1")
        for text in ["2024-02-30 10:00", "10:00"] { #expect(set(text) == "2025-01-09 10:00") }
        #expect(set("0044-03-15 10:00:00 BC") == "2025-01-09 10:00:00")
        for text in ["2024-01-0210:00", "Jan 5 2025 10:00"] { #expect(set(text) == nil) }
    }

    @Test(arguments: [
        "infinity", "-infinity", "0000-00-00", "0000-00-00 00:00:00", "2024-00-10", "0044-03-15 BC", "2023-02-29", "24-1-1", "", "12024-01-01",
    ])
    func aCalendarCannotShow(text: String) {
        #expect(CellInput.day(in: text) == nil)
    }

    @Test func aTimeIsEditedWithoutTheMarkOfUTC() {
        let shown = "2024-01-02T03:04:05.123Z"
        let types: [(String, DriverID)] = [
            ("timestamp without time zone", .postgres), ("timestamp with time zone", .postgres), ("datetime(3)", .mysql),
        ]
        for (type, driver) in types {
            #expect(CellInput(catalogType: type, driver: driver).edited(shown) == "2024-01-02T03:04:05.123")
        }
        #expect(CellInput(catalogType: "datetimeoffset", driver: .sqlserver).edited(shown) == shown && CellInput.text.edited(shown) == shown)
    }

    /// The time that is entered in a `TIMESTAMP` is in the zone the column is
    /// shown in.
    @Test func aTimestampOfMySQLIsEnteredAsItIsShown() throws {
        let shown = "2024-01-02T03:04:05.123Z"
        let bySession = ColumnInput(catalogType: "timestamp(3)", driver: .mysql, isNullable: true)
        #expect(bySession.input.edited(shown) == shown)
        #expect(try bySession.entered("2024-01-02 03:04") == "2024-01-02T03:04:00")

        let inUTC = bySession.shownInUTC
        #expect(inUTC.input.edited(shown) == "2024-01-02T03:04:05.123")
        #expect(try inUTC.entered("2024-01-02 03:04") == "2024-01-02T03:04:00+00:00")
        #expect(try inUTC.entered("0000-00-00 00:00:00") == "0000-00-00T00:00:00")
        for text in ["2038-01-19 00:00", "2038-01-18 23:00-05:00", "2024-01-02 03:04 Asia/Tokyo"] {
            #expect(throws: CellInput.Refusal.self) { try inUTC.entered(text) }
        }

        let other = ColumnInput(catalogType: "datetime", driver: .mysql, isNullable: true)
        #expect(other.shownInUTC == other)
    }
}

private actor TypesConnection: DriverConnection {
    struct Types: ValueTypeReading, CheckConditionReading {
        let types: Result<[String: ColumnValueType], DriverError>
        let checks: Result<[TableCheck], DriverError>

        func checkConditions(of table: TableRef) async throws -> [TableCheck] { try checks.get() }
        func valueTypes(in table: TableRef) async throws -> [String: ColumnValueType] { try types.get() }
        func databases() async throws -> [DatabaseInfo] { [] }
        func objects(in database: String?) async throws -> [SchemaObject] { [] }
        func tableDetail(_ ref: TableRef) async throws -> TableDetail { throw DriverError.unsupported("not scripted") }
        func tableStats(_ ref: TableRef) async throws -> TableStats { throw DriverError.unsupported("not scripted") }
        func ddl(of object: SchemaObject) async throws -> String { "" }
    }

    nonisolated let id = UUID()
    nonisolated let introspector: any Introspector

    init(types: Result<[String: ColumnValueType], DriverError>, checks: Result<[TableCheck], DriverError> = .success([])) {
        introspector = Types(types: types, checks: checks)
    }

    nonisolated func execute(_ sql: String) -> AsyncThrowingStream<ResultEvent, any Error> { AsyncThrowingStream { $0.finish() } }
    nonisolated func cancelCurrentQuery() {}
    func setDatabase(_ name: String) {}
    func ping() -> Bool { true }
    func close() {}
}
