import BerryDriverKit
import BerryDriverSQLite
import Foundation
import Testing

@testable import BerryCore

@Suite("Statement parameters")
struct StatementParametersTests {
    private func names(_ sql: String, _ driver: DriverID) -> [String] {
        StatementParameters.uses(in: sql, driver: driver).map(\.name)
    }

    private func text(_ name: String, _ value: String, _ type: ParameterType = .text) -> TypedParameter {
        TypedParameter(name: name, type: type, value: .text(value))
    }

    @Test(arguments: [DriverID.postgres, .mysql, .sqlite, .libsql, .sqlserver])
    func aNameAfterAColonIsAParameter(driver: DriverID) {
        #expect(names("SELECT * FROM t WHERE a=:id AND (b > :from OR c = :id) LIMIT :n", driver) == [":id", ":from", ":id", ":n"])
        #expect(names("SELECT ':id', ' it''s :id' -- :id\n/* :id */ FROM t WHERE at > '10:30' AND \"a:b\" = 1", driver).isEmpty)
        // A placeholder of a saved query is another thing.
        #expect(names("SELECT ${1:label}", driver).isEmpty)
    }

    @Test func whatOnlyLooksLikeAParameterIsNone() {
        #expect(names("SELECT a::date, '1'::int, (b)::text, c ::int, d:: int, x[1:2], x[lo:hi], x[:hi], x[lo :hi]", .postgres).isEmpty)
        #expect(names("SELECT data ? 'k', data ?| ARRAY['a'], data @? '$.a', data @> '{}' FROM t", .postgres).isEmpty)
        #expect(names("SELECT $$ :id $1 $$, $tag$ :id $tag$, f(a := 1), E'\\' :id'", .postgres).isEmpty)
        #expect(names("DO $$ BEGIN PERFORM :id; END $$", .postgres).isEmpty)
        #expect(names("SELECT @x, @@version, @y := 2, 'a\\' ?', `b?`, \"c?\" # ?\n", .mysql).isEmpty)
        #expect(names("DECLARE @x int = 1; SELECT @x, geometry::Parse('POINT(1 1)'), [a:b], N':id'; again: GOTO again", .sqlserver).isEmpty)
        #expect(names("SELECT a ? b, $1", .sqlserver).isEmpty)
        #expect(names("SELECT json_extract(a, '$.x'), \"$a\", [@b] FROM t", .sqlite).isEmpty)
        #expect(names("SELECT :id", .mongodb).isEmpty)
    }

    @Test func theNotationOfTheEngineCountsToo() {
        #expect(names("SELECT $1, $2::int, $1, a$1 FROM t", .postgres) == ["$1", "$2", "$1"])
        #expect(names("SELECT ?, ? FROM t WHERE a = :a", .mysql) == ["?1", "?2", ":a"])
        #expect(names("SELECT ?, ?7, @a, $b, :c", .sqlite) == ["?1", "?7", "@a", "$b", ":c"])
        #expect(names("SELECT ?1, ?, ?4, ?", .sqlite) == ["?1", "?2", "?4", "?5"])
        #expect(names("SELECT ARRAY[:a, :b], x[(:c)], ARRAY[[:d]], :day::date, x[1]", .postgres) == [":a", ":b", ":c", ":d", ":day"])
        #expect(names("SELECT * FROM \"T\" WHERE id = ?", .dynamodb) == ["?1"])
    }

    /// A bare `?` is known by the name it is compared with. Where the code
    /// says more or less than that, it has none.
    @Test func aBarePlaceIsKnownByTheCodeBeforeIt() {
        let expected: [(sql: String, subjects: [String?])] = [
            ("UPDATE t SET a=?, `b c` = ? WHERE t.id <> ?", ["a =", "`b c` =", "t.id <>"]),
            ("SELECT * FROM t WHERE day not between ? and ? AND name like ? LIMIT ?, ?",
             ["day NOT BETWEEN", "day NOT BETWEEN ? AND", "name LIKE", "LIMIT", nil]),
            ("INSERT INTO t (a, b) VALUES (?, ?)", [nil, nil]),
            ("SELECT ?, a + b = ?, lower(a) = ?, a = -?, NOT ?, a + ?", [nil, nil, nil, nil, nil, nil]),
        ]
        for (sql, subjects) in expected {
            #expect(StatementParameters.uses(in: sql, driver: .mysql).map(\.subject) == subjects, "\(sql)")
        }
        let codes = StatementParameters.uses(in: "select ?, -- one\n A FROM t where x=?", driver: .sqlite).map(\.code)
        #expect(codes == ["SELECT", ", A FROM t WHERE x ="])
    }

    @Test func theDefinitionOfARoutineHasNone() {
        #expect(names("CREATE PROCEDURE p() BEGIN UPDATE t SET a = :a; SELECT ?; END", .mysql).isEmpty)
        #expect(names("CREATE DEFINER=`a`@`b` TRIGGER g BEFORE INSERT ON t FOR EACH ROW BEGIN SET NEW.a = :a; END", .mysql).isEmpty)
        #expect(names("CREATE OR ALTER PROC p AS BEGIN SELECT :a; END", .sqlserver).isEmpty)
        #expect(names("CREATE TRIGGER g AFTER INSERT ON t BEGIN UPDATE t SET a = :a; END", .sqlite).isEmpty)
    }

    /// The values of a prepared statement come with its EXECUTE.
    @Test func thePlacesOfAPreparedStatementAreItsOwn() {
        let script = "PREPARE p (int) AS SELECT * FROM t WHERE id = $1"
        #expect(names(script, .postgres).isEmpty)
        #expect(names("/* once */ prepare p as select $1, $2", .postgres).isEmpty)
        #expect(StatementParameters.refusal(of: script, driver: .postgres) == nil)
        // Nobody else gives this one a value.
        #expect(names("PREPARE p AS SELECT $1, :id", .postgres) == [":id"])
        #expect(StatementParameters.refusal(of: "PREPARE p AS SELECT :id", driver: .postgres) == .statement(lead: "PREPARE"))
        #expect(StatementParameters.refusal(of: "EXECUTE p (:id)", driver: .postgres) == .statement(lead: "EXECUTE"))
    }

    /// Statements that share a variable are sent as one text, and the table
    /// can be made by any of them.
    @Test(arguments: [
        "DECLARE @d date = :d; SELECT * INTO #t FROM a WHERE day = @d",
        "DECLARE @d date = :d; CREATE TABLE #t (day date); INSERT INTO #t VALUES (@d)",
        "SELECT a, (SELECT 1) AS b INTO [#t] FROM a WHERE day = :d",
    ])
    func aTemporaryTableIsFoundInEveryPart(sql: String) {
        #expect(StatementParameters.refusal(of: sql, driver: .sqlserver) == .temporaryTable)
    }

    /// `##t` belongs to the session, and OUTPUT writes to a table that is
    /// there already.
    @Test(arguments: [
        "SELECT * INTO ##t FROM a WHERE day = :d",
        "DELETE FROM a OUTPUT deleted.id INTO #t WHERE day = :d",
        "INSERT INTO a (day) OUTPUT inserted.id INTO #t SELECT day FROM b WHERE day = :d",
        "MERGE INTO #t USING a ON #t.id = a.id WHEN MATCHED THEN UPDATE SET day = :d;",
    ])
    func aTableThatStaysIsNoTemporaryOne(sql: String) {
        #expect(StatementParameters.refusal(of: sql, driver: .sqlserver) == nil)
    }

    /// It reads like a parameter.
    @Test(arguments: [(":r setup.sql", ":r"), ("-- first\n:SETVAR city Oslo\nSELECT 1", ":setvar")])
    func aLineForSqlcmdIsNamedAsOne(sql: String, command: String) {
        #expect(StatementParameters.refusal(of: sql, driver: .sqlserver) == .clientCommand(command))
        #expect(StatementParameters.refusal(of: sql, driver: .sqlite) != .clientCommand(command))
    }

    @Test func eachEngineIsSentItsOwnPlaceholders() throws {
        let sql = "SELECT :a, :b::text, :a"
        let given = [text(":a", "x"), text(":b", "y"), text(":other", "z")]
        let postgres = try StatementParameters.bind(sql, to: given, driver: .postgres)
        #expect(postgres.sql == "SELECT $1, $2::text, $1")
        #expect(postgres.values.map(\.value) == [.text("x"), .text("y")])
        let mysql = try StatementParameters.bind("SELECT :a, ?, :a", to: given + [text("?1", "q")], driver: .mysql)
        #expect(mysql.sql == "SELECT ?, ?, ?")
        #expect(mysql.values.map(\.value) == [.text("x"), .text("q"), .text("x")])
        let sqlite = try StatementParameters.bind("SELECT :a, :b, :a", to: given, driver: .sqlite)
        #expect(sqlite.sql == "SELECT ?1, ?2, ?1")
        let sqlServer = try StatementParameters.bind("DECLARE @b int = 1; SELECT :a, :b, :A, @b", to: given + [text(":A", "w")], driver: .sqlserver)
        #expect(sqlServer.sql == "DECLARE @b int = 1; SELECT @a, @b_2_value, @A_3_value, @b")
        #expect(sqlServer.values.map(\.name) == ["@a", "@b_2_value", "@A_3_value"])
    }

    @Test func aTypeIsWrittenWhereTheServerWouldGuessAnother() throws {
        let day = text(":d", "2026-01-02", .date), time = text(":t", "2026-01-02 03:04+07", .timestamp)
        #expect(try StatementParameters.bind("SELECT :d, :t", to: [day, time], driver: .postgres).sql == "SELECT $1::date, $2::timestamptz")
        let numbers = [
            TypedParameter(name: ":i", type: .integer, value: .int(7)),
            TypedParameter(name: ":l", type: .integer, value: .int(3_000_000_000)),
            TypedParameter(name: ":n", type: .decimal, value: .null),
            TypedParameter(name: ":b", type: .boolean, value: .bool(true)), text(":t", "x"),
        ]
        #expect(try StatementParameters.bind("SELECT :i + :l, :n, :b, :t, :i", to: numbers, driver: .postgres).sql
            == "SELECT $1::integer + $2::bigint, $3::numeric, $4::boolean, $5, $1::integer")
        #expect(try StatementParameters.bind("SELECT :d", to: [text(":d", "1.250", .decimal)], driver: .mysql).sql
            == "SELECT CAST(? AS DECIMAL(65, 3))")
        #expect(try StatementParameters.bind("SELECT :d", to: [text(":d", "1.25", .decimal)], driver: .sqlite).values[0].value == .double(1.25))
    }

    /// PostgreSQL gives a parameter the type of its first place, and this
    /// place has none.
    @Test func aTextThatIsAskedForNullIsAPlaceOfItsOwn() throws {
        let given = [text(":id", "x"), text(":n", "7", .integer)]
        let bound = try StatementParameters.bind(
            "SELECT 1 FROM t WHERE (:id IS NULL OR id = :id) AND (:id is not null OR id = :id) AND :n IS NULL",
            to: given, driver: .postgres
        )
        #expect(bound.sql
            == "SELECT 1 FROM t WHERE ($1::text IS NULL OR id = $2) AND ($1::text is not null OR id = $2) AND $3::integer IS NULL")
        #expect(bound.values.map(\.value) == [.text("x"), .text("x"), .text("7")])
        #expect(bound.values.map(\.name) == ["$1", "$2", "$3"])
        #expect(try StatementParameters.bind("SELECT :id IS NULL, :id", to: given, driver: .sqlite).sql == "SELECT ?1 IS NULL, ?1")
    }

    @Test(arguments: [
        ("SELECT 1 WHERE (:id) IS NULL OR a = :id", "SELECT 1 WHERE ($1::text) IS NULL OR a = $2"),
        ("SELECT 1 WHERE ((:id)) is not null AND a = :id", "SELECT 1 WHERE (($1::text)) is not null AND a = $2"),
        ("SELECT 1 WHERE :id ISNULL OR a = :id", "SELECT 1 WHERE $1::text ISNULL OR a = $2"),
        ("SELECT 1 WHERE $1 notnull", "SELECT 1 WHERE $1::text notnull"),
        ("SELECT 1 WHERE :id /* none */ IS -- at all\n NULL", "SELECT 1 WHERE $1::text /* none */ IS -- at all\n NULL"),
        ("SELECT (:id) IS NULL", "SELECT ($1::text) IS NULL"),
        // The function, the list or the comparison has a type for it.
        ("SELECT f(:id) IS NULL, \"f\"((:id)) IS NULL, a IN (:id) IS NULL", "SELECT f($1) IS NULL, \"f\"(($1)) IS NULL, a IN ($1) IS NULL"),
        ("SELECT (a = :id) IS NULL, (a, :id) IS NULL", "SELECT (a = $1) IS NULL, (a, $1) IS NULL"),
        ("SELECT a = :id IS NULL, a = (:id) IS NULL", "SELECT a = $1 IS NULL, a = ($1) IS NULL"),
        ("SELECT a, (:id) IS NULL, :id IS NULL", "SELECT a, ($1::text) IS NULL, $1::text IS NULL"),
        ("SELECT :id IS NOT DISTINCT FROM NULL, :id IS", "SELECT $1 IS NOT DISTINCT FROM NULL, $1 IS"),
    ])
    func everyFormOfTheQuestionForNullHasAType(sql: String, sent: String) throws {
        let given = [text(":id", "x"), text("$1", "x")]
        #expect(try StatementParameters.bind(sql, to: given, driver: .postgres).sql == sent)
    }

    @Test func nothingIsSentWithoutAValueOrForAStatementThatTakesNone() {
        #expect(throws: ParameterMissing(name: ":b")) {
            try StatementParameters.bind("SELECT :a, :b", to: [text(":a", "x")], driver: .postgres)
        }
        #expect(StatementParameters.refusal(of: "CREATE TABLE t (a int DEFAULT :a)", driver: .postgres) == .statement(lead: "CREATE"))
        #expect(StatementParameters.refusal(of: "SELECT * FROM \"T\" WHERE id = ?", driver: .dynamodb) == .engine)
        #expect(StatementParameters.refusal(of: "SELECT * INTO #t FROM a WHERE id = :id", driver: .sqlserver) == .temporaryTable)
        #expect(StatementParameters.refusal(of: "INSERT INTO #t VALUES (:id)", driver: .sqlserver) == nil)
        #expect(StatementParameters.refusal(of: "(SELECT :id)", driver: .postgres) == nil)
        #expect(StatementParameters.refusal(of: "CREATE TABLE t (a int)", driver: .postgres) == nil)
    }

    @Test func aPlaceInTheSentTextIsFoundInTheWrittenOne() throws {
        let sql = "SELECT 'ễ', :name, :name FROM missing"
        let bound = try StatementParameters.bind(sql, to: [text(":name", "a")], driver: .postgres)
        func offset(of word: String, in text: String) -> Int {
            text.utf8.distance(from: text.startIndex, to: text.range(of: word)!.lowerBound)
        }
        #expect(bound.place(.utf8(offset(of: "missing", in: bound.sql))) == .utf8(offset(of: "missing", in: sql)))
        #expect(bound.place(.utf8(offset(of: "$1", in: bound.sql))) == .utf8(offset(of: ":name", in: sql)))
        #expect(bound.place(.scalar(9)) == .scalar(9))
        let scalars = bound.sql.unicodeScalars.count - "missing".count + 1
        #expect(bound.place(.scalar(scalars)) == .scalar(sql.unicodeScalars.count - "missing".count + 1))
        #expect(bound.place(.rest("missing", line: 1)) == .utf8(offset(of: "missing", in: sql)))
        for outside in [-1, bound.sql.utf8.count + 1, .max] { #expect(bound.place(.utf8(outside)) == .utf8(outside)) }
    }

    @Test func theValuesAreLeftOutOfAMessage() throws {
        let long = String(repeating: "abcdefghij", count: 5)
        let given = [text(":a", "secret"), text(":b", long), TypedParameter(name: ":c", type: .integer, value: .int(4))]
        let bound = try StatementParameters.bind("SELECT :a, :b, :c", to: given, driver: .postgres)
        #expect(bound.masked("Key (x)=(secret) is taken, 'secret', secretary, 14, 4.")
            == "Key (x)=(••••••) is taken, '••••••', secretary, 14, ••••••.")
        #expect(bound.masked("Duplicate entry '\(long.prefix(30))' for key") == "Duplicate entry '••••••' for key")
    }

    @Test func aFailureIsShownWithoutTheValues() {
        var fields = ServerErrorFields()
        fields.detail = "Key (email)=(ann@example.com) already exists."
        let failure = QueryFailure(DriverError.queryFailed(message: "duplicate key ann@example.com", code: nil, fields: fields))
        let masked = failure.masked([text(":email", "ann@example.com")])
        #expect(masked.message == "duplicate key ••••••")
        #expect(masked.fields?.detail == "Key (email)=(••••••) already exists.")
        #expect(failure.masked([]) == failure)
    }

    /// SQLite quotes the value in this error.
    @Test func theHistoryGetsNeitherTheValueNorAMessageWithIt() async throws {
        let session = Session(
            id: UUID(), profileID: UUID(), isProduction: false, config: .sqlite(path: ":memory:", name: "history"),
            connection: try await SQLiteDriver().connect(.sqlite(path: ":memory:")), capabilities: Capabilities(),
            dialect: SQLiteDialect(), driverDisplayName: "SQLite", tunnel: nil, recordHistory: true
        )
        let sql = "SELECT json_extract('{}', :path)"
        var shown = ""
        let recorded = try await RecordedHistory.statements(of: session, atLeast: 1) {
            do {
                for try await _ in QueryService.execute(sql, on: session, autoLimit: nil, parameters: [text(":path", "private")]) {}
            } catch {
                shown = error.localizedDescription
            }
        }
        #expect(shown.contains("private"))
        #expect(recorded.map(\.sql) == [sql])
        let stored = try #require(recorded.first?.errorMessage)
        #expect(!stored.contains("private") && stored.contains(SQLSecretRedactor.mask))
        await session.connection.close()
    }
}
