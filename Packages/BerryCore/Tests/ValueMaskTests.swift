import BerryDriverKit
import Foundation
import Testing

@testable import BerryCore

/// The error texts are those of PostgreSQL, MySQL, SQL Server, SQLite,
/// MongoDB and Elasticsearch, with values that stand in the statement and
/// values that only the server knows. The time limit is part of the tests:
/// a check that is not linear takes minutes for the long texts.
@Suite("Values in a statement and its error", .timeLimit(.minutes(5)))
struct ValueMaskTests {
    private static let names = ["users", "people", "Order Items", "id", "name", "email", "age", "city", "users_email_key"]

    private func makeMask(_ language: ValueMask.Language, _ names: [String] = names) -> ValueMask { ValueMask(names: names, language: language) }

    // MARK: Statements

    @Test(arguments: [
        ("INSERT INTO users (email, age) VALUES ('ann@example.com', 41)", .postgres,
         "INSERT INTO users (email, age) VALUES ('VALUE_1', VALUE_2)"),
        ("SELECT * FROM users WHERE id = 'x' OR age = 'x' OR city = 'y'", .mysql,
         "SELECT * FROM users WHERE id = 'VALUE_1' OR age = 'VALUE_1' OR city = 'VALUE_2'"),
        ("SELECT E'it\\'s', N'é', ''", .postgres, "SELECT E'VALUE_1', NAME_1'VALUE_2', ''"),
        // A string of MySQL, and a name nobody knows elsewhere.
        ("SELECT * FROM users WHERE name = \"Ann\"", .mysql, "SELECT * FROM users WHERE name = \"VALUE_1\""),
        ("SELECT * FROM users WHERE name = \"Ann\"", .postgres, "SELECT * FROM users WHERE name = \"NAME_1\""),
        ("SELECT \"name\" FROM \"Order Items\" WHERE name = \"users\"", .postgres, nil),
        ("SELECT * FROM users WHERE name = \"users\"", .mysql, "SELECT * FROM users WHERE name = \"VALUE_1\""),
        // Without rows where some belong, any word can be a value.
        ("INSERT INTO people (\"Ann Lee\", Bob, 41)", .postgres, "NAME_1 NAME_2 NAME_3 (\"NAME_4\", NAME_5, VALUE_1)"),
        ("INSERT INTO people VALEUS (Ann, \"Ann\", Ann)", .sqlite, "INSERT INTO people NAME_1 (NAME_2, \"NAME_2\", NAME_2)"),
        // Quotes of a text processor, one of them without its other half.
        ("SELECT id FROM people WHERE name = ‘Max Long’ AND city = 'x'", .postgres, "SELECT id FROM people WHERE name = ‘NAME_1 NAME_2’ AND city = 'VALUE_1'"),
        ("SELECT id FROM people WHERE name = “Order 5” AND id = 5", .mysql, "SELECT id FROM people WHERE name = “NAME_1 VALUE_1” AND id = VALUE_1"),
        ("SELECT id FROM people WHERE name = «Max Long» AND city = ‘email", .sqlite, "SELECT id FROM people WHERE name = «NAME_1 NAME_2» AND city = ‘NAME_3"),
        // Another spelling can be another value.
        ("SELECT ann, \"Ann\", \"ann\", \"ANN\", ann FROM users", .sqlite,
         "SELECT NAME_1, \"NAME_2\", \"NAME_1\", \"NAME_3\", NAME_1 FROM users"),
        ("UPDATE users SET name = Hanoi WHERE name = hanoi", .postgres, "UPDATE users SET name = NAME_1 WHERE name = NAME_2"),
        ("SELECT \"Name\", \"name\", NAME FROM users", .postgres, "SELECT \"NAME_1\", \"name\", NAME FROM users"),
        // Values that lack their quotes.
        ("INSERT INTO people VALUES (Max, Long Day, NULL, now(), max(id)), (x-email)", .postgres,
         "INSERT INTO people VALUES (NAME_1, NAME_2 NAME_3, NULL, NAME_4(), NAME_5(NAME_6)), (NAME_7-NAME_8)"),
        ("INSERT INTO people (id, name) VALUES (1, 'x') ON DUPLICATE KEY UPDATE name = VALUES(name)", .mysql,
         "INSERT INTO people (id, name) VALUES (VALUE_1, 'VALUE_2') ON DUPLICATE KEY UPDATE name = VALUES(name)"),
        ("INSERT INTO people (id) SELECT id FROM users", .postgres, nil), ("INSERT INTO people DEFAULT VALUES RETURNING id", .postgres, nil),
        ("SELECT values FROM users WHERE id = 1", .postgres, "SELECT values FROM users WHERE id = VALUE_1"),
        ("INSERT INTO people (id) VALUES (1) ON DUPLICATE KEY UPDATE id = 2; INSERT INTO people (name) VALUES (Max);", .mysql,
         "INSERT INTO people (id) VALUES (VALUE_1) ON DUPLICATE KEY UPDATE id = VALUE_2; INSERT INTO people (name) VALUES (NAME_1);"),
        ("SELECT id FROM people; INSERT INTO people (Max, city); DELETE FROM users", .postgres,
         "SELECT id FROM people; NAME_1 NAME_2 NAME_3 (NAME_4, NAME_5); DELETE FROM users"),
        ("SELECT id FROM people INSERT INTO people (Max)", .sqlserver, "SELECT id FROM people NAME_1 NAME_2 NAME_3 (NAME_4)"),
        ("SELECT id FROM people INSERT people (Max, city)", .sqlserver, "SELECT id FROM people NAME_1 NAME_2 (NAME_3, NAME_4)"),
        ("MERGE people USING users ON id = id WHEN NOT MATCHED THEN INSERT (id) (Max)", .sqlserver,
         "MERGE people USING users ON id = id WHEN NOT MATCHED THEN NAME_1 (NAME_2) (NAME_3)"),
        ("MERGE INTO people USING users ON (id = id) WHEN NOT MATCHED THEN INSERT (id, name) VALUES (1, Max)", .sqlserver,
         "MERGE INTO people USING users ON (id = id) WHEN NOT MATCHED THEN INSERT (id, name) VALUES (VALUE_1, NAME_1)"),
        ("INSERT INTO people (id) VALUES (1) ON DUPLICATE KEY UPDATE id = 2 REPLACE INTO people VALUES (Max)", .mysql,
         "INSERT INTO people (id) VALUES (VALUE_1) ON DUPLICATE KEY UPDATE id = VALUE_2 REPLACE INTO people VALUES (NAME_1)"),
        ("INSERT INTO people (id) SELECT id FROM users ON DUPLICATE KEY UPDATE id = VALUES(id), name = CONCAT(VALUES(name), name)", .mysql, nil),
        ("INSERT INTO people ('id', name) VALUES (1, Max)", .mysql, "INSERT INTO people ('VALUE_1', name) VALUES (VALUE_2, NAME_1)"),
        ("SELECT INSERT(name, 1, 2, 'x') FROM people", .mysql, "SELECT INSERT(name, VALUE_1, VALUE_2, 'VALUE_3') FROM people"),
        ("INSERT INTO people DEFAULT VALUES (Max)", .postgres, "INSERT INTO people DEFAULT VALUES (NAME_1)"),
        ("MERGE people USING users ON id = id WHEN NOT MATCHED INSERT (id) (Max)", .sqlserver,
         "MERGE people USING users ON id = id WHEN NOT MATCHED NAME_1 (NAME_2) (NAME_3)"),
        ("INSERT INTO people.copy (Max, Long)", .sqlserver, "NAME_1 NAME_2 NAME_3.NAME_4 (NAME_5, NAME_6)"),
        ("INSERT INTO people VALUE {'id': 5, 'name': Max, 'city': copy}", .dynamodb,
         "INSERT INTO people VALUE {'VALUE_1': VALUE_2, 'VALUE_3': NAME_1, 'VALUE_4': NAME_2}"),
        // Rows in the place of a table.
        ("SELECT * FROM ((5, Max), (Long, 6)) AS v (id, name) WHERE id = 5", .postgres,
         "SELECT * FROM ((VALUE_1, NAME_1), (NAME_2, VALUE_2)) AS NAME_3 (id, name) WHERE id = VALUE_1"),
        ("SELECT * FROM people JOIN ((Max, 5)) v ON id = 5", .mysql, "SELECT * FROM people JOIN ((NAME_1, VALUE_1)) NAME_2 ON id = VALUE_1"),
        ("MERGE people USING (5, Max) AS s ON id = 5", .sqlserver, "MERGE people USING (VALUE_1, NAME_1) AS NAME_2 ON id = VALUE_1"),
        ("SELECT id FROM ((people JOIN users USING (id, name)) JOIN city ON id = id)", .postgres, nil),
        ("SELECT * FROM (VALUES Max, Long) x", .postgres, "SELECT * FROM (VALUES NAME_1, NAME_2) NAME_3"),
        ("CREATE TABLE city PARTITION OF people FOR VALUES IN (Max)", .postgres, "CREATE TABLE city PARTITION OF people FOR VALUES NAME_1 (NAME_2)"),
        // A `;` that came too early, and the data of a dump.
        ("INSERT INTO people VALUES (1); (2, Max)", .postgres, "INSERT INTO people VALUES (VALUE_1); (VALUE_2, NAME_1)"),
        // Only a clause ends the rows, also one that is misspelt.
        ("INSERT INTO people VALUES (1) on Max, (Long)", .postgres, "INSERT INTO people VALUES (VALUE_1) NAME_1 NAME_2, (NAME_3)"),
        ("INSERT INTO people VALUES (1) from Max, (Long)", .sqlite, "INSERT INTO people VALUES (VALUE_1) NAME_1 NAME_2, (NAME_3)"),
        ("INSERT INTO people (id) VALUES (1) ON DUPLCIATE KEY UPDATE id = 2", .mysql,
         "INSERT INTO people (id) VALUES (VALUE_1) ON NAME_1 KEY UPDATE id = VALUE_2"),
        ("INSERT INTO people (id) VALUES (1) ON CONFILCT (id) DO NOTHING", .postgres,
         "INSERT INTO people (id) VALUES (VALUE_1) ON NAME_1 (id) DO NOTHING"),
        ("INSERT INTO people (id) SELECT value(id) FROM users", .sqlserver, "INSERT INTO people (id) SELECT value(NAME_1) FROM users"),
        ("INSERT INTO people (1, 'x'); 2, Max)", .mysql, "NAME_1 NAME_2 NAME_3 (VALUE_1, 'VALUE_2'); VALUE_3, NAME_4)"),
        ("INSERT INTO people (1, 'x'); Max, 2)", .sqlite, "NAME_1 NAME_2 NAME_3 (VALUE_1, 'VALUE_2'); NAME_4, VALUE_3)"),
        ("INSERT INTO people VALUES; Max, 5", .postgres, "INSERT INTO people VALUES; NAME_1, VALUE_1"),
        ("INSERT INTO people VALUES; ROW(5, Max)", .mysql, "INSERT INTO people VALUES; NAME_1(VALUE_1, NAME_2)"),
        ("INSERT INTO people VALUES (1, 'x'); 2, Long", .sqlserver, "INSERT INTO people VALUES (VALUE_1, 'VALUE_2'); VALUE_3, NAME_1"),
        ("INSERT INTO people VALUES (1); SELECT id FROM people", .postgres, "INSERT INTO people VALUES (VALUE_1); SELECT id FROM people"),
        ("5\tMax\temail", .postgres, "VALUE_1\tNAME_1\tNAME_2"),
        ("(SELECT id FROM people) UNION (SELECT id FROM users)", .postgres, nil), ("COPY people FROM stdin", .postgres, nil),
        ("COPY people FROM stdin;\n1\tMax", .postgres, "COPY people FROM stdin;\nVALUE_1\tNAME_1"),
        ("COPY people FROM stdin\nLong\tMax", .postgres, "COPY people FROM stdin\nNAME_1\tNAME_2"),
        ("COPY people FROM STDIN WITH (FORMAT csv, HEADER)\n1,Max", .postgres, "COPY people FROM STDIN WITH (FORMAT csv, HEADER)\nVALUE_1,NAME_1"),
        ("SELECT x.id FROM (VALUES (1, Max)) x WHERE id > 1", .postgres, "SELECT NAME_1.id FROM (VALUES (VALUE_1, NAME_2)) NAME_1 WHERE id > VALUE_1"),
        ("SELECT u.id FROM users u ORDER BY Ann", .postgres, "SELECT NAME_1.id FROM users NAME_1 ORDER BY NAME_2"),
        ("SELECT id, ann.lee@corp.net FROM users", .postgres, "SELECT id, NAME_1.NAME_2@NAME_3.NAME_4 FROM users"),
        ("SELECT @ann, #lee, @@rowcount FROM [Ann]", .sqlserver, "SELECT @NAME_1, #NAME_2, @@NAME_3 FROM [NAME_4]"),
        ("SELECT $$Ann$$, $lee$Lee$lee$", .postgres, "SELECT $$VALUE_1$$, $$VALUE_2$$"),
        ("SELECT 0xDEADBEEF, 5.25, 3f25e0, 1e5", .postgres, "SELECT VALUE_1, VALUE_2, VALUE_3, VALUE_4"),
        ("SELECT * FROM users WHERE id IN (1, 2, 3, 4, 5, 6, 7, 8, -9)", .sqlite, "SELECT * FROM users WHERE id IN (VALUE_1)"),
        // Comments go, and one line of MySQL's ends where the server ends it.
        ("SELECT id -- for Ann\nFROM users /* Ann /* Lee */ */", .postgres, "SELECT id\nFROM users"),
        // Those of another language are none here, but their words go too.
        ("SELECT id --first order\nFROM users", .mysql, "SELECT id --NAME_1 NAME_2\nFROM users"),
        ("SELECT id # first order\nFROM users", .postgres, "SELECT id # NAME_1 NAME_2\nFROM users"),
        ("SELECT id #first order\nFROM users", .sqlite, "SELECT id #NAME_1 NAME_2\nFROM users"),
        ("SELECT id // first order\nFROM users", .sqlserver, "SELECT id // NAME_1 NAME_2\nFROM users"),
        ("SELECT 5--3, id FROM users", .mysql, "SELECT VALUE_1--VALUE_2, id FROM users"),
        ("SELECT city #>> 'x', id FROM users", .postgres, "SELECT city #>> 'VALUE_1', id FROM users"),
        ("SELECT id FROM #name", .sqlserver, nil),
        ("SELECT id # Ann\rLee\nFROM users", .mysql, "SELECT id\nFROM users"),
        ("SELECT id FROM users -- Ann\rWHERE name = 'Ann'", .sqlite, "SELECT id FROM users"),
        ("SELECT id FROM users -- Ann\rWHERE name = 'Ann'", .postgres, "SELECT id FROM users WHERE name = 'VALUE_1'"),
    ] as [(String, DriverID, String?)])
    func onlyWhatIsKnownStays(statement: String, driver: DriverID, expected: String?) {
        var mask = makeMask(.sql(driver))
        let sent = mask.mask(statement: statement)
        #expect(sent == expected ?? statement)
        #expect(sent.flatMap { mask.restore($0) } == statement || statement.contains("--") || statement.contains("#"))
    }

    /// The word itself is never sent, only what it can have been meant for: at
    /// most three words, one edit away up to five letters and two after that.
    @Test(arguments: [
        ("SELECT id FORM usres WEHRE id = 5", "SELECT id NAME_1 NAME_2 NAME_3 id = VALUE_1",
         ["NAME_1 resembles: FROM, FOR", "NAME_2 resembles: users", "NAME_3 resembles: WHERE"]),
        ("SELECT lenght(emial) FROM users", "SELECT NAME_1(NAME_2) FROM users", ["NAME_1 resembles: LENGTH", "NAME_2 resembles: email"]),
        // In quotes, in a list of values or with a digit it can be a value.
        ("SELECT \"nmae\", 'nmae', users2 FROM \"usres\"", "SELECT \"NAME_1\", 'VALUE_1', NAME_2 FROM \"NAME_3\"", []),
        ("INSERT INTO users VALUES (Max, emial)", "INSERT INTO users VALUES (NAME_1, NAME_2)", []),
    ])
    func aMisspeltWordIsSaidToResembleOthers(statement: String, expected: String, resemblances: [String]) {
        var mask = makeMask(.sql(.postgres))
        #expect(mask.mask(statement: statement) == expected)
        #expect(mask.resemblances == resemblances)
        var plain = makeMask(.sql(.postgres))
        plain.looksForMisspellings = false
        #expect(plain.mask(statement: statement) == expected)
        #expect(plain.resemblances.isEmpty)
    }

    /// `Price` differs from the name of the schema only in its case.
    @Test func whatCanBeAValueOfAScriptResemblesNothing() {
        var mask = makeMask(.script, ["users", "email", "price", "active"])
        _ = mask.mask(statement: "db.usres.fnid({ emial: Price, a: [Active, prise], Actve: 1, b: Actve, c: x.Price, d: f(Emial), e: 5 Prices, Active: 1 })")
        #expect(mask.resemblances == ["NAME_1 resembles: users", "NAME_2 resembles: find", "NAME_3 resembles: email"])
    }

    @Test func theNearestNamesComeFirst() {
        let names = ["customer_acme", "orders", "order_items", "user", "users"]
        #expect(ValueMask.nearest(names, to: "usres", limit: 20) == ["users", "user"])
        #expect(ValueMask.nearest(names, to: "order", limit: 1) == ["orders"])
        #expect(ValueMask.nearest(names, to: "x", limit: 20).isEmpty)
    }

    /// Nothing tells any more what is inside the quotes.
    @Test(arguments: [
        ("INSERT INTO people (name) VALUES ('O'Brien')", .postgres), ("SELECT id FROM people WHERE name = 'Ann", .mysql),
        ("SELECT id /* Ann", .sqlite), ("SELECT id /*!50000 , Ann */ FROM people", .mysql), ("SELECT $a$Ann", .postgres),
        ("{\"index\": \"people\", \"name\": \"O\"Brien\"}", nil), ("db.people.find({ name: 'O'Brien' })", nil), ("db.people.find() /* Ann", nil),
    ] as [(String, DriverID?)])
    func aTextThatCannotBeReadIsNotSent(statement: String, driver: DriverID?) {
        var mask = makeMask(driver.map { .sql($0) } ?? .script)
        #expect(mask.mask(statement: statement) == nil)
        #expect(!ValueMask.canRead(statement, in: driver.map { .sql($0) } ?? .script))
        #expect(mask.restore(statement) == nil)
    }

    /// Two apostrophes in one value close every quote. The words between them
    /// are known ones, so nothing but the place tells that they are values.
    @Test(arguments: [
        ("UPDATE people SET name = 'Ann's order from Max's list' WHERE id = 5", .postgres), ("SELECT id FROM people WHERE name = 'It's Max's first order'", .mysql),
        ("SELECT id FROM people WHERE name = 'Ann's order from Max's list'", .sqlserver), ("SELECT id FROM people WHERE name = \"the \"Max Long\" order\"", .mysql),
        ("SELECT id FROM people WHERE name = \"the \"Max Long\" order\"", .sqlite), ("SELECT id FROM people WHERE name = Max Long' AND city = Active'", .postgres),
        ("db.people.find({ name: 'it's max size and Ann's' })", nil), ("{\"query\": {\"match\": {\"name\": \"the \"max size\" filter\"}}}", nil),
    ] as [(String, DriverID?)])
    func aQuoteThatClosesTooEarlyIsNotSent(statement: String, driver: DriverID?) {
        var mask = makeMask(driver.map { .sql($0) } ?? .script)
        #expect(mask.mask(statement: statement) == nil)
        #expect(!ValueMask.canRead(statement, in: driver.map { .sql($0) } ?? .script))
    }

    /// The sign itself is a word of no language, so it is replaced as well.
    @Test func anAccentInThePlaceOfAQuoteIsOne() {
        var mask = makeMask(.sql(.sqlserver))
        #expect(mask.mask(statement: "SELECT id FROM people WHERE name = ´Max Long´") == "SELECT id FROM people WHERE name = NAME_1NAME_2 NAME_3NAME_1")
    }

    /// What can touch a quote in a text that is right.
    @Test(arguments: [
        ("SELECT N'x', X'4D', _utf8mb4'x', DATE'2024-01-02'", .mysql), ("SELECT E'x'::text, U&'x', INTERVAL'1 day'", .postgres),
        ("SELECT id FROM people WHERE name = 'x'\u{A0}AND id = 5", .sqlite),
        ("SELECT $$x$$LANGUAGE", .postgres), ("SELECT 'it''s'||'x'", .sqlite), ("db.people.find({name:\"x\",\"id\":5})", nil),
    ] as [(String, DriverID?)])
    func aPrefixOfATextIsNoReasonToRefuseIt(statement: String, driver: DriverID?) {
        var mask = makeMask(driver.map { .sql($0) } ?? .script)
        #expect(mask.mask(statement: statement) != nil)
    }

    @Test(arguments: [
        (#"db.users.find({ email: "ann@mail.com", age: { $gt: 41 } }).limit(5) // Ann"#,
         #"db.users.find({ email: "VALUE_1", age: { $gt: VALUE_2 } }).limit(VALUE_3)"#),
        (#"db.getCollection("users").aggregate([{ $group: { x: "$city", n: { $sum: 1 } } }, { $match: { name: /^Ann/i } }])"#,
         #"db.getCollection("VALUE_1").aggregate([{ $group: { NAME_1: "VALUE_2", NAME_2: { $sum: VALUE_3 } } }, { $match: { name: /VALUE_4/i } }])"#),
        // A word of the language is one in its exact spelling, and in quotes only as a key.
        (#"db.users.find({ "$set": "$set", "max": "max", "Max": Max, city: max, a: ["size", "size"] })"#,
         #"db.users.find({ "$set": "VALUE_1", "max": "VALUE_2", "VALUE_3": NAME_1, city: max, NAME_2: ["VALUE_4", "VALUE_4"] })"#),
        ("db.users.find({ city: “max size”, id: 5 })", "db.users.find({ city: “NAME_1 NAME_2”, id: VALUE_1 })"),
        ("db.usres.fnid({ emial: Price, city: citty })", "db.NAME_1.NAME_2({ NAME_3: NAME_4, city: NAME_5 })"),
        (#"{"path": /home/guy}"#, #"{"path": /VALUE_1/NAME_1}"#), (#"{"path": /home/gus}"#, #"{"path": /VALUE_1/NAME_1}"#),
        ("db.users.find({ name: /Ann/im })", "db.users.find({ name: /VALUE_1/im })"),
        (#"{"op": "search", "collection": "users", "vector": [0.1, -0.2, 3, 4, 5, 6, 7, 8, -9e-3], "filter": {"Ann": "Huế"}}"#,
         #"{"op": "VALUE_1", "collection": "VALUE_2", "vector": [VALUE_3], "filter": {"VALUE_4": "VALUE_5"}}"#),
        (#"{"index":"people","query":{"term":{"ann@mail.com":"it\"s"}}}"#, #"{"index":"VALUE_1","query":{"term":{"VALUE_2":"VALUE_3"}}}"#),
        ("db.users.find({ Ann: `x ${Lee}`, $grater: 5/Ann })", "db.users.find({ NAME_1: `VALUE_1`, $NAME_2: VALUE_2/NAME_1 })"),
    ])
    func onlyTheWordsOfTheShellStayInAScript(script: String, expected: String) {
        var mask = makeMask(.script)
        #expect(mask.mask(statement: script) == expected)
        #expect(mask.restore(expected) == script.replacingOccurrences(of: " // Ann", with: ""))
    }

    // MARK: Errors

    @Test(arguments: [
        ("duplicate key value violates unique constraint \"users_email_key\"", nil),
        ("Key (email)=(bob@mail.com) already exists.", "Key (email)=(NAME_1) already exists."),
        ("Failing row contains (7, null, Bob is wrong, 2024-01-02).", "Failing row contains (NAME_1)."),
        ("invalid input syntax for type integer: \"Bob\"", "invalid input syntax for type integer: \"NAME_1\""),
        ("syntax error at or near \"INTO\"", "syntax error at or near \"NAME_1\""),
        // It is in doubt which marks belong together.
        ("invalid input syntax for type integer: \"a\" Max\" is wrong", "invalid input syntax for type integer: NAME_1 is wrong"),
        ("Duplicate entry 'O'Brien' for key 'users.name'", "Duplicate entry NAME_1"),
        ("Key (name)=(a (b) c) already exists.", "Key NAME_1 already exists."),
        ("near 'max(' at line 1", "near NAME_1 at line VALUE_1"),
        ("value too long for type character varying(10)", "value too long for type character varying NAME_1"),
        ("function max(text, integer) does not exist", "function max NAME_1 does not exist"),
        ("column de l'ordre n'existe", "column NAME_1 NAME_2"),
        ("column \"nmae\" does not exist", "column \"NAME_1\" does not exist"),
        ("Perhaps you meant to reference the column \"users.name\".", nil),
        ("relation \"Order Items\" does not exist", nil),
        ("relation \"usres\" does not exist", "relation \"NAME_1\" does not exist"),
        ("Table 'shop.order' doesn't exist", "Table 'NAME_1' doesn't exist"), ("Can't find field's index 'users'", nil),
        // Two parts can be one value with quotes in it, so only a word of the servers stays between them.
        ("order 'a' max 'b' order", "order 'NAME_1' NAME_2 'NAME_3' order"),
        ("wrong code 482913", "wrong code VALUE_1"),
        ("Unknown postal code 94107 at line 918273", "Unknown NAME_1 code VALUE_1 at line VALUE_2"),
        ("date (19800101), text(5551234), 1,200.50", "date NAME_1, VALUE_1"),
        ("UNIQUE constraint failed: users.email", nil),
        ("User arn:aws:iam::123456789012:user/ann of 64af00c2e1b2", "User NAME_1:NAME_2:NAME_3::VALUE_1:user/NAME_4 of VALUE_2"),
        ("Relation »users« gibt es, »Max« nicht", "Relation »users« NAME_1 NAME_2, »NAME_3« NAME_4"),
        ("« Active » : „users“ “Bob” ‘Bob’ ‹Bob›", "«NAME_1» : „users“ “NAME_2” ‘NAME_2’ ‹NAME_2›"),
        ("Schlüssel »(email)=(Bob)« existiert", "NAME_1 NAME_2 NAME_3"), ("「Bob」は無効", "NAME_1"),
        ("table users doesn't have Bob's name", "table users doesn't have NAME_1 name"),
    ] as [(String, String?)])
    func aValueOnlyTheServerKnowsIsLeftOut(message: String, expected: String?) {
        var mask = makeMask(.sql(.postgres))
        _ = mask.mask(statement: "SELECT id")
        #expect(mask.mask(message: message) == expected ?? message)
    }

    @Test func theSameThingHasTheSameWordInTheError() {
        var mask = makeMask(.sql(.postgres))
        #expect(mask.mask(statement: "INSERT INTO users VALUES ('it''s Ann', 5, Lee)") == "INSERT INTO users VALUES ('VALUE_1', VALUE_2, NAME_1)")
        #expect(mask.mask(message: "Key (name)=(Lee) already exists.") == "Key (name)=(NAME_1) already exists.")
        #expect(mask.mask(message: "Key (name)=(it's Ann) already exists.") == "Key NAME_2 already exists.")
        #expect(mask.mask(message: "column \"lee\"") == "column \"NAME_1\"")
    }

    /// Also when it is a word of the language or a name of the schema.
    @Test(arguments: [
        ("INSERT INTO people VALUES (5, 'Max', 'email')", .postgres, "Failing row contains (5, Max, email, null).",
         "Failing row contains (NAME_1)."),
        ("INSERT INTO people VALUES ('Max')", .postgres, "Key (name)=(Max) already exists.", "Key (name)=(VALUE_1) already exists."),
        ("SELECT max(id) FROM people", .mysql, "Duplicate entry 'max-Long' for key 'users.name'", "Duplicate entry 'NAME_1' for key 'users.name'"),
        ("SELECT id FROM people", .sqlserver, "The duplicate key value is (Max, email).", "The duplicate key value is (NAME_1)."),
        ("SELECT id FORM people WHERE name = 'Max Long' LIMIT 5", .mysql, "near 'FORM people WHERE name = 'Max Long' LIM' at line 1",
         "near NAME_2 at line VALUE_3"),
        // One value begins with another one, or has a word of the language.
        ("INSERT INTO people VALUES ('Ann', 'Ann''s first order')", .mysql, "Duplicate entry 'Ann's first order' for key 'users.name'", "Duplicate entry NAME_1"),
        ("SELECT id FROM people WHERE id = 'Active order'", .postgres, "Syntax für Typ integer: »Active order«", "Syntax NAME_1 NAME_2 integer: »VALUE_1«"),
        ("SELECT id FROM people WHERE id = 'Active order'", .postgres, "missing ORDER: Active order", "missing NAME_1: NAME_2 NAME_3"),
        ("SELECT \"Max\" FROM people", .sqlite, "no such column: Max", "no such column: NAME_1"),
        // A name of people, and a word of the servers behind "too".
        ("INSERT INTO people VALUES (5, 'Long Max')", .mysql, "Data too long for column 'name' at row 1", "Data too long for column 'name' at row VALUE_3"),
        ("INSERT INTO people VALUES (5, 'Long Max')", .mysql, "Wrong name: Long", "Wrong name: NAME_1"),
        ("db.people.insertOne({ name: \"max\" })", nil, "E11000 dup key: { name: \"max\", id: \"size\" }", "E11000 dup key: NAME_1"),
    ] as [(String, DriverID?, String, String)])
    func aValueOfTheStatementIsOneInTheErrorToo(statement: String, driver: DriverID?, message: String, expected: String) {
        var mask = makeMask(driver.map { .sql($0) } ?? .script)
        #expect(mask.mask(statement: statement) != nil)
        #expect(mask.mask(message: message) == expected)
    }

    @Test func aPartOfTheStatementIsWhatWasSentForIt() {
        var mask = makeMask(.sql(.mysql))
        _ = mask.mask(statement: "SELCT max(id) FORM people WHERE name = 'Ann' OR 'Ann' = 5 AND id IN (max, 5)")
        #expect(mask.sent(for: "FORM") == "NAME_2" && mask.sent(for: "WHERE name = 'Ann'") == "WHERE name = 'VALUE_1'")
        for text in ["peop", "= 'An", "Ann", "FROM"] { #expect(mask.sent(for: text) == nil) }
        _ = mask.mask(statement: "SELECT max(id); INSERT INTO people VALUES (max)")
        #expect(mask.sent(for: "max") == nil)
    }

    /// As in a function that writes a value into its statement as it is.
    @Test func aValueOfTheStatementIsOneInTheNextStatementToo() {
        var mask = makeMask(.sql(.postgres))
        #expect(mask.mask(statement: "SELECT archive('Max', 'it is an email')") == "SELECT NAME_1('VALUE_1', 'VALUE_2')")
        #expect(mask.mask(statement: "SELECT id FROM users WHERE name = Max OR city = \"email\"") == "SELECT id FROM users WHERE name = NAME_2 OR city = \"NAME_3\"")
        #expect(mask.resemblances.isEmpty)
        // In quotes, and only a part of the value.
        mask = makeMask(.sql(.postgres))
        #expect(mask.mask(statement: "SELECT archive('5 Order Items')") == "SELECT NAME_1('VALUE_1')")
        #expect(mask.mask(statement: "SELECT id FROM \"Order Items\"") == "SELECT id FROM \"NAME_2\"")
    }

    @Test func aLongErrorIsCutAlsoWithItsValues() {
        for keepsValues in [false, true] {
            var mask = ValueMask(names: [], language: .sql(.postgres), keepsValues: keepsValues)
            let sent = mask.mask(message: String(repeating: "x", count: 100_000))
            #expect(sent.count < 5_000 && sent.hasSuffix("… (cut)"))
        }
        // The quote that would tell where the value ends is cut off.
        var mask = makeMask(.sql(.postgres))
        #expect(mask.mask(message: "near 'a' max " + String(repeating: "order ", count: 1_000)) == "near NAME_1… (cut)")
    }

    @Test func aPlaceholderIsKnownInAnyText() {
        let sql = ValueMask.Language.sql(.postgres)
        for text in ["UPDATE t SET a = 'VALUE_1'", "SELECT name_2", "SELECT '%XVALUE_12%'"] {
            #expect(ValueMask.hasPlaceholder(text, names: ["t"], in: sql))
        }
        for text in ["SELECT 'VALUE'", "SELECT Value_1 FROM t"] { #expect(!ValueMask.hasPlaceholder(text, names: ["value_1"], in: sql)) }
        // MongoDB gives an index this name.
        #expect(!ValueMask.hasPlaceholder("db.t.dropIndex(\"name_1\")", names: [], in: .script))
        #expect(ValueMask.hasPlaceholder("db.t.find({ a: \"VALUE_1\" })", names: [], in: .script))
    }

    @Test func everythingStaysWhenItIsToGoAlong() {
        let statement = "SELECT 'O'Brien', 5 -- Ann"
        var mask = ValueMask(names: [], language: .sql(.postgres), keepsValues: true)
        #expect(mask.mask(statement: statement) == statement)
        #expect(mask.mask(message: "near 'Brien'") == "near 'Brien'")
        #expect(mask.restore("SELECT 5") == "SELECT 5")
    }

    @Test func aNameOfTheSchemaIsNotTakenForAValue() {
        var mask = makeMask(.sql(.postgres), ["value_1", "XNAME_2"])
        #expect(mask.examples == ("XXVALUE_1", "XXNAME_1"))
        #expect(mask.mask(statement: "SELECT value_1, 'a'") == "SELECT value_1, 'XXVALUE_1'")
        #expect(mask.restore("SELECT value_1, 'XXVALUE_1'") == nil || mask.restore("SELECT 'XXVALUE_1'") == "SELECT 'a'")
    }

    // MARK: Secrets

    @Test(arguments: [
        "CREATE USER ann", "alter /* x */ role ann with superuser", "CREATE USER ann IDENTIFIED BY 'x'", "DROP USER IF EXISTS ann_lee",
        "CREATE USER IF NOT EXISTS ann_lee", "CREATE ROLE ann WITH hunter2", "CREATE ROLE ann WITH PASSWRD hunter2", "SET PASSWORD = 'x'",
        "CREATE LOGIN ann WITH hunter2", "GRANT SELECT ON orders TO ann_lee", "REVOKE ALL ON t FROM ann", "ALTER TABLE t OWNER TO ann",
        "SET SESSION AUTHORIZATION ann", "SET ROLE ann", "SET DEFAULT ROLE ann TO lee", "EXECUTE AS USER = 'ann'", "CREATE SECRET s (TYPE s3)",
        "SELECT * FROM t WHERE api_key = 'x'", "SELECT \"x-api-key\" FROM t", "UPDATE t SET ssh_key = 'x'", "UPDATE t SET signing_key = 'x'",
        "UPDATE t SET pass = 'x'", "UPDATE t SET passwort = 'x'", "UPDATE t SET mat_khau = 'x'", "UPDATE t SET mật_khẩu = 'x'",
        "UPDATE t SET pin = 4111", "SELECT access_token FROM t", "SELECT pasword FROM t", "UPDATE t SET pw = 'x'", "SELECT pgp_sym_decrypt(a, 'x') FROM t", "PRAGMA key = 'x'",
        "SELECT dblink('postgresql://ann:x@db/shop')", "OPEN MASTER KEY", "ATTACH DATABASE 'a.db' AS a KEY hunter2", "DETACH DATABASE a",
        "db.auth('ann', 'x')", "db.changeUserPassword('ann', 'x')", "db.createUser({ user: 'ann' })", "db.updateUser('ann', {})",
        "db.runCommand({ usersInfo: 'ann' })", "db.grantRolesToUser('ann', [])", "{\"filter\": {\"accessToken\": \"x\"}}",
        "{\"filter\": {\"APIKey\": \"x\"}}",
    ])
    func aStatementAboutSecretsIsKnown(statement: String) { #expect(ValueMask.isAboutSecrets(statement)) }

    @Test(arguments: [
        "SELECT name FROM users WHERE id = 5", "SELECT author, key FROM books", "db.users.find({ role: 5 })", "UPDATE users SET role = 'admin'",
        "UPDATE orders SET user_id = 5", "CREATE TABLE city (id int PRIMARY KEY, user_id int, FOREIGN KEY (user_id) REFERENCES users (id))",
        "ALTER TABLE users ADD CONSTRAINT users_email_key UNIQUE (email)", "INSERT INTO users (id) VALUES (1) ON CONFLICT DO UPDATE SET role = 5",
        "SELECT * FROM user", "SELECT id FROM auth.users", "SELECT total_tokens FROM t", "SELECT 'https://example.com/a', 'ann@example.com'", "CREATE INDEX by_user ON orders (user_id)",
    ])
    func anotherStatementIsNotRefused(statement: String) { #expect(!ValueMask.isAboutSecrets(statement)) }

    @Test(arguments: [
        "smtp_password", "old_password", "api_token", "clientSecret", "api key", "mật_khẩu", "pin", "DB_PASS_2", "api_key_prod", "secret_value",
        "password_old", "password_prod", "access_token_old", "token_value", "jwt_prod", "otp_seed", "private_key_pem", "secret_key_base",
        "encryption_key_v2", "api_keys", "refresh_tokens", "password_hash", "salt", "auth_string", "mat_khau_cu",
    ])
    func aColumnThatCanHoldASecretIsNamed(name: String) { #expect(ValueMask.namesSecret(name)) }

    @Test(arguments: [
        "auth_provider", "token_type", "tokenType", "failed_password_attempts", "password_days", "pin_order", "password_length", "token_count",
        "token_version", "auth_method", "auth_status", "grant_type", "max_tokens", "total_tokens", "name",
    ])
    func aColumnWithAFactAboutASecretIsNot(name: String) { #expect(!ValueMask.namesSecret(name)) }

    @Test(arguments: [
        ("role \"ann_lee\" does not exist", true), ("Access denied for user 'ann'@'%'", true), ("Login failed for user 'ann'.", true),
        ("password authentication failed", true), ("User: arn:aws:iam::1:user/ann is not authorized", true),
        ("unable to open database: /Users/ann.lee/clients.db", true), ("invalid access token", true),
        ("unrecognized token: \"#\"", false), ("Unexpected token ? in JSON", false), ("[match] unknown token [START_ARRAY] after [query]", false),
        ("duplicate key value violates unique constraint \"users_email_key\"", false), ("Key (email)=(x) already exists.", false),
        ("Duplicate entry 'x' for key 'users.name'", false), ("relation \"user\" does not exist", false),
        ("permission denied for table orders", false), ("no such table: users", false),
    ])
    func anErrorAboutSecretsIsKnown(message: String, expected: Bool) {
        #expect(ValueMask.isAboutSecrets(message, isMessage: true) == expected)
    }

    // MARK: Any statement

    /// None of these is close to a word of a language.
    private static let markers = ["zqann", "zqlee", "deadbeef", "918273"]
    /// How a value can be written, also wrongly.
    private static let forms = [
        "Zqann", "zqann@zqlee.com", "Zqann Zqlee", "'Zqann'", "'Zqann''s Zqlee'", "'O'Zqann'", "'Zqann's Zqlee'", "'Zqann", "Zqann'",
        "'Zqann\\'s Zqlee'", "'Zqann\\'", "\"Zqann\"", "\"Zqann \"Zqlee\"\"", "\"Zqann", "Zqann\"", "`Zqann`", "`Zqann", "[Zqann]", "[Zqann",
        "E'Zqann\\'Zqlee'", "N'Zqann'", "$$Zqann$$", "$Zqann$Zqlee$Zqann$", "$1Zqann", "@Zqann", "#Zqann", ":Zqann(Zqlee)", "918273",
        "0xDEADBEEF", "918273Zqann", "-918273.918273", "'918273'", "-- Zqann\n", "-- Zqann\rZqlee\n", "--Zqann\n", "# Zqann\rZqlee\n",
        "/* Zqann */", "/* Zqann /* Zqlee */ Zqann */", "/* Zqann", "/*! Zqann */", "/*!50000 Zqann */", "// Zqann\n", "“Zqann”", "‘Zqann’",
        "Zqann\u{0}Zqlee", "Zqann\u{2028}Zqlee", "/Zqann/i", "\"$Zqann\"", "{ Zqann: Zqlee }", "Zqann\\", "ÄZqann", "😀Zqann",
    ]
    private static let statements = [
        "INSERT INTO people ( name , age ) VALUES ( 5 , NULL )", "INSERT INTO people VALEUS ( 5 )", "INSERT people ( 5 , 6 )",
        "SELECT name FROM people WHERE age = 5 AND city IN ( 5 ) ORDER BY name LIMIT 5", "SELCT * FORM usres WEHRE nmae LIKE 5",
        "SELECT count ( * ) FROM users GROUP BY city HAVING max ( age ) > 5", "UPDATE people SET name = 5 WHERE id = 5",
        "UPDTE people name = 5", "DELETE FROM people WHERE id BETWEEN 5 AND 6", "CREATE TABLE city ( id int DEFAULT 5 , CHECK ( id > 5 ) )",
        "WITH x AS ( SELECT 5 ) SELECT * FROM x JOIN people ON x . id = people . id", "CALL archive ( 5 ) ; EXEC archive 5",
        "SELECT CASE WHEN id = 5 THEN 5 ELSE 5 END AS x FROM people",
    ]
    private static let scripts = [
        "db . people . find ( { name : 5 , age : { $gt : 5 } } ) . limit ( 5 )", "db . people . inserOne ( { name : 5 } )",
        "{ \"op\" : \"search\" , \"collection\" : \"people\" , \"filter\" : { \"name\" : 5 } }",
        "{ \"index\" : \"people\" , \"query\" : { \"terms\" : { \"name\" : [ 5 , 6 ] } } , \"size\" : 5",
    ]
    /// `?` is a piece of the statement.
    private static let errors = [
        "syntax error at or near \"?\"", "column \"?\" does not exist", "Key (name)=(?) already exists.", "Failing row contains (5, ?, null).",
        "You have an error in your SQL syntax; check the manual that corresponds to your MySQL server version for the right syntax to use near '?' at line 1",
        "Duplicate entry '?' for key 'people.name'", "no such column: ?", "Conversion failed when converting the varchar value '?' to data type int.",
        "failed to parse field [age] of type [integer]. Preview of field's value: '?'", "?",
    ]

    /// Every way to write a value at every place of every statement, before
    /// the word there or instead of it, and what a server can say of it.
    private func check(_ statements: [String], _ language: ValueMask.Language) {
        let mask = makeMask(language)
        var sent = 0, all = 0
        for statement in statements {
            let words = statement.components(separatedBy: " ")
            for place in 0...words.count {
                for (index, form) in Self.forms.enumerated() {
                    let next = min(words.count, place + (place + index) % 2)
                    let text = (words[..<place] + [form] + words[next...]).joined(separator: " ")
                    var mask = mask
                    all += 1
                    var texts: [String] = []
                    if let masked = mask.mask(statement: text) {
                        sent += 1
                        texts.append(masked)
                    }
                    let error = Self.errors[(all + index) % Self.errors.count], start = text.index(text.startIndex, offsetBy: all % text.count)
                    texts.append(mask.mask(message: error.replacingOccurrences(of: "?", with: String(text[start...]))))
                    for masked in texts where Self.markers.contains(where: masked.lowercased().contains) {
                        Issue.record("\(language): \(text)\n\(masked)")
                    }
                }
            }
        }
        // Most of the texts can be read, so this is no test of a refusal.
        #expect(sent * 2 > all, "\(sent) of \(all)")
    }

    /// What is sent is the same whichever word the value is, so it does not
    /// say that it is one of the language or of the schema.
    private func checkWords(_ statements: [String], _ forms: [String], _ language: ValueMask.Language) {
        func sent(_ statement: String, _ value: String) -> [String] {
            var mask = makeMask(language)
            let read = mask.mask(statement: statement.replacingOccurrences(of: "§", with: value)) ?? "unread"
            return [read] + mask.resemblances + Self.rowErrors.map { mask.mask(message: $0.replacingOccurrences(of: "?", with: value)) }
        }
        for statement in statements {
            for form in forms {
                let expected = sent(statement.replacingOccurrences(of: "?", with: form), "Zqann")
                #expect(expected[0] != "unread")
                for word in Self.words {
                    #expect(sent(statement.replacingOccurrences(of: "?", with: form), word) == expected, "\(word) in \(form)")
                }
            }
        }
    }

    private static let words = ["Max", "max", "Long", "SELECT", "from", "email", "Email", "users", "error", "column", "size", "match", "usres"]
    private static let rowErrors = [
        "duplicate key: Key (id, name)=(5, ?) already exists.", "Failing row contains (5, ?, null).", "Duplicate entry '?-5' for key 'people.name'",
        "The duplicate key value is (?, 5).", "invalid input syntax for type integer: \"?\"", "Incorrect integer value: '?' for column 'id' at row 1",
        "dup key: { name: \"?\" }", "Preview of field's value: '?'", "syntax error at or near \"'?'\"", "near ''?', 5)' at line 1",
    ]

    @Test(arguments: [DriverID.postgres, .mysql, .sqlserver, .sqlite, .libsql])
    func aValueThatIsAWordIsMaskedLikeAnyOther(driver: DriverID) {
        let statements = [
            "INSERT INTO people (id, name) VALUES (5, ?)", "INSERT INTO people VALEUS (?, 5)", "SELCT id FORM people WEHRE name = ? LIMIT 5",
            "UPDATE people SET name = ? WHERE id IN (?, ?)", "INSERT INTO people VALUES (§, 5)", "SELECT 'a' ? FROM people",
        ]
        checkWords(statements, ["'§'", "'x § y'", "'§''s'", "N'§'", "‘§’", "“§”"] + (driver == .mysql ? ["\"§\""] : []), .sql(driver))
    }

    @Test func aValueThatIsAWordIsMaskedInAScriptToo() {
        let statements = [
            "db.people.insertOne({ id: 5, name: ? })", "db.people.fnd({ name: ? }, 5", "{\"index\": \"people\", \"query\": {\"term\": {\"name\": ?}}}",
            "{\"filter\": [{\"name\": [?, ?, {\"id\": ?}]}]}",
        ]
        checkWords(statements, ["\"§\"", "\"$§\"", "'§'", "`§ x`", "/§/i", "‘§’", "“§”"], .script)
    }

    // MARK: Any value

    /// The same numbers in every run.
    struct Numbers: RandomNumberGenerator {
        var state: UInt64 = 374
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    private static let valueWords = [
        "Zqann", "zqlee", "Müller", "Max", "max", "Long", "SELECT", "from", "Order", "date", "Active", "integer", "First", "Grant", "NULLS", "error", "entry",
    ]
    private static let marks = ["'", "\"", "`", "»", "«", "„", "“", "”", "‘", "’", "‚", "‹", "›", "(", ")", "[", "]", "{", "}", "「", "」", "''", ") (", "' '", "\" \""]

    /// One to five words with marks between and inside them, in half of the
    /// values the same mark, which can close the quotes a server puts there.
    private static func value(_ numbers: inout Numbers) -> String {
        var value = ""
        let mark = Bool.random(using: &numbers) ? marks.randomElement(using: &numbers) : nil
        for index in 0..<Int.random(in: 1...5, using: &numbers) {
            if index > 0 { value += [" ", " ", " ", ", ", "-", "="].randomElement(using: &numbers)! }
            var word = valueWords.randomElement(using: &numbers)!
            for _ in 0..<[0, 0, 0, 1, 1, 2].randomElement(using: &numbers)! {
                let place = [word.startIndex, word.endIndex, word.index(word.startIndex, offsetBy: 2)].randomElement(using: &numbers)!
                word.insert(contentsOf: mark ?? marks.randomElement(using: &numbers)!, at: place)
            }
            value += word
        }
        return value
    }

    private static func count(_ text: String) -> [String: Int] {
        text.split { !$0.isLetter && !$0.isNumber && $0 != "_" }.reduce(into: [:]) { $0[$1.lowercased(), default: 0] += 1 }
    }

    /// PostgreSQL, MySQL and MariaDB, SQL Server, SQLite, MongoDB,
    /// Elasticsearch and Qdrant, in English, German, French, Spanish and
    /// Italian.
    private static let messages = [
        "Key (name)=(?) already exists.", "Failing row contains (5, ?, null).", "invalid input syntax for type integer: \"?\"",
        "syntax error at or near \"?\"", "new row for relation \"people\" violates check constraint \"?\" of column \"name\"",
        "ungültige Eingabesyntax für Typ integer: »?«", "Schlüssel »(name)=(?)« existiert bereits.", "Fehler bei »people« oder »?« in ORDER BY",
        "syntaxe en entrée invalide pour le type integer : « ? »", "La clé « (name)=(?) » existe déjà.", "l'entrée « ? » n'est pas de type date",
        "la sintaxis de entrada no es válida para tipo integer: «?»", "Ya existe la llave (name)=(?).", "sintassi di input non valida per il tipo integer: \"?\"",
        "Duplicate entry '?' for key 'people.name'", "Duplicate entry '5-?' for key 'people.name'", "Incorrect integer value: '?' for column 'id' at row 1",
        "You have an error in your SQL syntax; check the manual for the right syntax to use near '?' at line 1", "Table 'shop.?' doesn't exist",
        "Data truncated for column `shop`.`?` at row 1", "Doppelter Eintrag '?' für Schlüssel 'people.name'",
        "Conversion failed when converting the varchar value '?' to data type int.", "The duplicate key value is (5, ?).",
        "Violation of UNIQUE KEY constraint 'x'. Cannot insert duplicate key in object 'dbo.people'. The duplicate key value is (?). The statement has been terminated.",
        "String or binary data would be truncated in table 'shop.dbo.people', column 'name'. Truncated value: '?'.",
        "Fehler beim Konvertieren des varchar-Werts „?“ in den int-Datentyp.", "Der Wert „?“ in „people“ (?) ist kein „?”",
        "near \"?\": syntax error", "unrecognized token: \"?\"", "malformed JSON near '?' in order",
        "E11000 duplicate key error collection: shop.people index: name_1 dup key: { name: \"?\" }", "unknown operator: '?'",
        "[match] query malformed, no start_object after query name [?]", "failed to parse field [age] of type [integer]. Preview of field's value: '?'",
        "For input string: \\\"?\\\"", "Collection `?` doesn't exist!", "Le nom ‘?’ ou ‚?‘, ‹?›, ›?‹ et “?”",
    ]

    /// The value of the statement, one that begins with another value there,
    /// or one that only the server knows.
    @Test(arguments: [DriverID.postgres, .mysql, .sqlserver, .sqlite, nil])
    func noWordOfAValueIsInAnError(driver: DriverID?) {
        var numbers = Numbers()
        let empty = makeMask(driver.map { .sql($0) } ?? .script)
        for round in 0..<600 {
            let value = Self.value(&numbers), start = String(value.prefix(value.count / 2)), known = round % 3
            let texts = (known == 0 ? [] : known == 1 ? [value] : [start, value]).map { text in
                driver == nil ? "\"" + text.replacingOccurrences(of: "\"", with: "\\\"") + "\"" : "'" + text.replacingOccurrences(of: "'", with: "''") + "'"
            }
            var mask = empty
            let statement = driver == nil ? "db.people.find({ id: [\(texts.joined(separator: ", "))] })" : "SELECT id FROM people WHERE id IN (5, \(texts.joined(separator: ", ")))"
            let sent = mask.mask(statement: statement)
            #expect(sent != nil)
            for message in Self.messages {
                let masked = Self.count(mask.mask(message: message.replacingOccurrences(of: "?", with: value))), own = Self.count(message)
                for word in Self.count(value).keys where !ValueMaskWords.messages.contains(word) && masked[word, default: 0] > own[word, default: 0] {
                    Issue.record("\(word) of \(value) in \(message)\n\(mask.mask(message: message.replacingOccurrences(of: "?", with: value)))")
                }
            }
        }
    }

    private static let rowWords = [
        "Max", "max", "Long", "SELECT", "from", "email", "Email", "users", "error", "match", "usres", "Grant", "values", "duplicate", "row",
    ]
    private static let rowOthers = [
        "", "12", "5.5", "'x'", "\"x\"", ".", "@", "/", "&", "+", "-", "%", "*", "::", ":", "=", "$1", "@x", "x.", "ann@", "NULL", "(", ")", "(5)", "[", "]", "ROW(",
        "f(", "ARRAY[", ",", "()", ")(", "), (",
    ]
    private static let rowFrames = [
        "INSERT INTO people (id, name) VALUES (5, ?)", "INSERT INTO people (id, name) VALUES (?, 5), (6, ?)", "INSERT INTO people VALUES ROW(5, ?)",
        "INSERT INTO people VALUES ((5, ?))", "INSERT INTO people VALUES 5, ?)", "INSERT INTO people VALUES (5, ?", "INSERT INTO people (id VALUES (5, ?)",
        "INSERT INTO people (id, name) VALUS (5, ?)", "INSERT INTO people VLAUES (?)", "insert into people value (?)", "INSERT INTO people (id) VLS (5, ?)",
        "INSERT INTO people (5, ?)", "INSRT INTO people VALUES (?)", "INSERT people VALUES (?) RETURNING id", "REPLACE INTO people VALUES (5, ?)",
        "INSERT INTO people VALUES (5; ?)", "INSERT INTO people (id) VAL (5, ?) ON CONFLICT (id) DO UPDATE SET id = 5",
        "WITH x AS (INSERT INTO people (5, ?) RETURNING id) SELECT id FROM x", "INSERT INTO people DEFAULT VALUES (5, ?)", "INSERT people (id) (5, ?)",
        "MERGE people USING users ON 1 = 1 WHEN NOT MATCHED THEN INSERT (id) (5, ?)", "SELECT * FROM (VALUES 5, ?) x", rowAlone,
        "INSERT INTO people (5, 'x'); 6, ?)", "INSERT INTO people VALUES; ROW(5, ?)",
    ]
    private static let rowAlone = "(5, ?)"

    private static func rowItem(_ numbers: inout Numbers) -> String {
        var words: [String] = []
        for _ in 0..<Int.random(in: 1...3, using: &numbers) {
            words.append(rowOthers.randomElement(using: &numbers)! + " " + rowWords.randomElement(using: &numbers)!)
        }
        return words.joined(separator: " ")
    }

    private func checkRows(_ frame: String, _ driver: DriverID, _ numbers: inout Numbers) {
        let parts = frame.components(separatedBy: "?")
        var statement = parts[0]
        for part in parts.dropFirst() {
            let item = Self.rowItem(&numbers)
            // Behind a bracket that closes these begin a clause or a statement.
            if item.range(of: "\\)\\s*(from|SELECT)", options: .regularExpression) != nil { return }
            statement += item + part
        }
        var mask = makeMask(.sql(driver))
        // An open bracket of SQL Server can begin a name that does not end.
        guard let sent = mask.mask(statement: statement) else { return }
        let masked = Self.count(sent), own = Self.count(frame), hasRow = statement.contains("ROW(")
        for word in Self.rowWords where !(word == "row" && hasRow) {
            let key = word.lowercased()
            if masked[key, default: 0] > own[key, default: 0] { Issue.record("\(word): \(statement)\n\(sent)") }
        }
        for line in mask.resemblances { #expect(line.contains("VALUE") || line.contains("INSERT"), "\(statement) \(line)") }
        #expect(mask.restore(sent) == statement)
    }

    /// Whatever stands in front of a word without quotes, in a row that is
    /// written right or wrong.
    @Test(arguments: [DriverID.postgres, .mysql, .sqlserver, .sqlite])
    func noWordOfARowIsLookedUp(driver: DriverID) {
        var numbers = Numbers()
        for frame in Self.rowFrames {
            for _ in 0..<150 { checkRows(frame, driver, &numbers) }
        }
    }

    /// The tools of a conversation read a whole tab, and one of SQL Server
    /// needs no `;`.
    @Test(arguments: [DriverID.postgres, .mysql, .sqlserver, .sqlite])
    func noWordOfARowIsLookedUpInAnyStatementOfATab(driver: DriverID) {
        var numbers = Numbers()
        let plain = [
            "SELECT * FROM people WHERE id = 5", "SELECT values FROM people", "UPDATE people SET name = 'x' WHERE id = 5", "DELETE FROM people",
            "INSERT INTO people (id) VALUES (5) ON DUPLICATE KEY UPDATE id = VALUES(id)", "INSERT INTO people (id) SELECT id FROM people",
            "INSERT INTO people DEFAULT VALUES", "CREATE TABLE city (id int DEFAULT 5)", "SELECT max(id FROM people", "SELECT id) FROM people",
        ]
        for _ in 0..<1_000 {
            var tab: [String] = []
            for _ in 0..<Int.random(in: 1...3, using: &numbers) {
                let isPlain = Bool.random(using: &numbers), texts = isPlain ? plain : Self.rowFrames
                tab.append(texts.randomElement(using: &numbers)!)
            }
            let place = Int.random(in: 0...tab.count, using: &numbers)
            tab.insert(Self.rowFrames.randomElement(using: &numbers)!, at: place)
            let needsMark = driver != .sqlserver || tab.contains(Self.rowAlone)
            let marks = needsMark ? ["; ", ";\n", " ;"] : ["; ", "\n", " "]
            checkRows(tab.joined(separator: marks.randomElement(using: &numbers)!), driver, &numbers)
        }
    }

    @Test(arguments: [DriverID.postgres, .mysql, .sqlserver, .sqlite, .libsql, .dynamodb, nil])
    func noValueOfAnyStatementStays(driver: DriverID?) { check(Self.statements, .sql(driver)) }

    @Test func noValueOfAnyScriptStays() { check(Self.scripts, .script) }

    @Test(arguments: [
        String(repeating: "CREATE ", count: 15_000), String(repeating: "SET or ", count: 15_000), String(repeating: "://", count: 34_000),
        String(repeating: "'a', ", count: 20_000), String(repeating: "1,", count: 50_000), String(repeating: "(", count: 100_000),
        String(repeating: "/* a */ ", count: 13_000), String(repeating: "x", count: 100_000), (0..<15_000).map { "name\($0)x" }.joined(separator: " "),
    ])
    func aLongTextIsReadOnce(text: String) {
        #expect(text.utf8.count >= 100_000)
        #expect(!ValueMask.isAboutSecrets(text) && !ValueMask.isAboutSecrets(text, isMessage: true))
        for language in [ValueMask.Language.sql(.postgres), .script] {
            var mask = makeMask(language, (0..<5_000).map { "table_\($0)_archive" })
            _ = mask.mask(statement: text)
            #expect(mask.mask(message: text).hasSuffix("… (cut)"))
        }
    }

    // MARK: Answers

    @Test(arguments: [
        ("SELECT * FROM users WHERE id = VALUE_2 AND name = 'VALUE_1'", "SELECT * FROM users WHERE id = 5 AND name = 'it''s Ann'"),
        // Other quotes, as for a name in the quotes of a string.
        ("SELECT 'NAME_1', 'VALUE_2', VALUE_3, '%VALUE_3%'", "SELECT 'Lee', '5', 7, '%7%'"),
        ("SELECT 'VALUE_9'", nil), ("SELECT VALUE_1", nil), ("SELECT \"VALUE_1\"", nil), ("SELECT NAME_1", nil), ("SELECT value_2", nil),
        ("SELECT 5 -- VALUE_2", nil), ("SELECT 5 -- the id", "SELECT 5 -- the id"), ("SELECT 'VALUE_2", nil), ("SELECT id", "SELECT id"),
    ])
    func whatWasLeftOutIsPutBackWhereItMeansTheSame(answer: String, expected: String?) {
        var mask = makeMask(.sql(.postgres))
        _ = mask.mask(statement: "SELECT 'it''s Ann', 5, \"Lee\", '7'")
        #expect(mask.restore(answer) == expected)
    }
}
