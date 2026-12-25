import BerryDriverKit
import Foundation
import Testing

@testable import BerryCore

/// The error texts are those of PostgreSQL, MySQL, SQL Server, SQLite,
/// MongoDB and Elasticsearch, with values that stand in the statement and
/// values that only the server knows.
@Suite("Values in a statement and its error")
struct ValueMaskTests {
    private func makeMask(names: [String] = [], _ texts: String...) -> ValueMask { ValueMask(names: names, avoiding: texts) }

    private func masked(_ statement: String, _ language: ValueMask.Language, names: [String] = []) -> String {
        var mask = makeMask(names: names, statement)
        return mask.mask(statement: statement, in: language)
    }

    @Test(arguments: [
        ("INSERT INTO users (email, age) VALUES ('ann@example.com', 41)", .postgres,
         "INSERT INTO users (email, age) VALUES ('VALUE_1', VALUE_2)"),
        ("SELECT * FROM t WHERE a = 'x' OR b = 'x' OR c = 'y'", .mysql, "SELECT * FROM t WHERE a = 'VALUE_1' OR b = 'VALUE_1' OR c = 'VALUE_2'"),
        ("SELECT E'it\\'s', N'é', '' -- for Ann\nFROM t /* Ann /* Lee */ */", .postgres,
         "SELECT E'VALUE_1', N'VALUE_2', '' -- VALUE_3\nFROM t /* VALUE_4 */"),
        ("SELECT 1 # Ann", .mysql, "SELECT VALUE_1 # VALUE_2"),
        ("SELECT * FROM t WHERE name = \"Ann\"", .mysql, "SELECT * FROM t WHERE name = \"VALUE_1\""),
        ("SELECT \"nmae\", \"Ann Lee\" FROM \"Order Items\" WHERE a = \"Ann\" AND b IN (\"Bob\")", .postgres,
         "SELECT \"nmae\", \"VALUE_1\" FROM \"Order Items\" WHERE a = \"VALUE_2\" AND b IN (\"VALUE_3\")"),
        ("SELECT * FROM t WHERE email = ann@example.com", .postgres, "SELECT * FROM t WHERE email = VALUE_1"),
        ("SELECT $$Ann$$, $q$Lee$q$", .postgres, "SELECT $$VALUE_1$$, $q$VALUE_2$q$"),
        ("DO $$ BEGIN PERFORM f('Ann'); END $$", .postgres, "DO $$ BEGIN PERFORM f('VALUE_1'); END $$"),
        ("SELECT [a] FROM t WHERE b = 'Ann", .sqlserver, "SELECT [a] FROM t WHERE b = 'VALUE_1"),
        ("SELECT * FROM t WHERE id IN (1, 2, 3, 4, 5, 6, 7, 8, -9)", .sqlite, "SELECT * FROM t WHERE id IN (VALUE_1)"),
        ("SELECT 'VALUE_1', 'b'", .sqlite, "SELECT 'XVALUE_1', 'XVALUE_2'"),
    ] as [(String, DriverID, String)])
    func theLiteralsOfAStatementAreLeftOut(statement: String, driver: DriverID, expected: String) {
        #expect(masked(statement, .sql(driver), names: ["Order Items"]) == expected)
    }

    @Test(arguments: [
        (#"db.users.find({ email: "ann@example.com", age: { $gt: 41 } }).limit(5) // Ann"#,
         #"db.users.find({ email: "VALUE_1", age: { $gt: VALUE_2 } }).limit(VALUE_3) //VALUE_4"#),
        (#"db.getCollection("users").aggregate([{ $group: { _id: "$city", n: { $sum: 1 } } }, { $match: { a: /^Ann/i } }])"#,
         #"db.getCollection("users").aggregate([{ $group: { _id: "$city", n: { $sum: VALUE_1 } } }, { $match: { a: /VALUE_2/i } }])"#),
        (#"{"op": "search", "collection": "users", "vector": [0.1, -0.2, 3, 4, 5, 6, 7, 8, -9e-3], "filter": {"city": "Huế"}}"#,
         #"{"op": "search", "collection": "users", "vector": [VALUE_1], "filter": {"city": "VALUE_2"}}"#),
        (#"{"op":"serch","index":"people","query":{"term":{"ann@example.com":"it\"s"}}}"#,
         #"{"op":"serch","index":"people","query":{"term":{"VALUE_1":"VALUE_2"}}}"#),
    ])
    func theValuesOfAScriptAreLeftOut(script: String, expected: String) throws {
        #expect(masked(script, .script) == expected)
        var mask = makeMask(script)
        let text = mask.mask(statement: script, in: .script)
        #expect(mask.restore(text, in: .script) == script)
    }

    @Test(arguments: [
        (.postgres, "duplicate key value violates unique constraint \"users_email_key\"", nil),
        (.postgres, "Key (email)=(bob@example.com) already exists.", "Key (email)=(VALUE_1) already exists."),
        (.postgres, "Key (email, city)=(Bob, Hà (Nội)) already exists.", "Key (email, city)=(VALUE_1) already exists."),
        (.postgres, "Failing row contains (7, null, Bob Ray, 2024-01-02).", "Failing row contains (VALUE_1)."),
        (.postgres, "invalid input syntax for type integer: \"Bob\"", "invalid input syntax for type integer: \"VALUE_1\""),
        (.postgres, "invalid input syntax for type integer: \"a\" Bob\"", "invalid input syntax for type integer: \"VALUE_1\""),
        (.postgres, "value too long for type character varying(10)", nil),
        (.postgres, "column \"nmae\" does not exist", nil),
        (.postgres, "function lower(integer) does not exist", nil),
        (.postgres, "Perhaps you meant to reference the column \"users.name\".", nil),
        (.postgres, "COPY users, line 3, column email: \"bob\"", "COPY users, line 3, column email: \"VALUE_1\""),
        (.mysql, "Duplicate entry 'bob@example.com' for key 'users.users_email_key'",
         "Duplicate entry 'VALUE_1' for key 'users.users_email_key'"),
        (.mysql, "Duplicate entry 'O'Brien' for key 'users.name'", "Duplicate entry 'VALUE_1' for key 'users.name'"),
        (.mysql, "Unknown column 'nmae' in 'field list'", nil),
        (.mysql, "Incorrect integer value: 'Bob' for column 'age' at row 1", "Incorrect integer value: 'VALUE_1' for column 'age' at row 1"),
        (.mysql, "Cannot add or update a child row: a foreign key constraint fails (`shop`.`users`, CONSTRAINT `users_email_key` FOREIGN KEY (`city`) REFERENCES `city` (`name`))",
         "Cannot add or update a child row: a foreign key constraint fails (`VALUE_1`.`users`, CONSTRAINT `users_email_key` FOREIGN KEY (`city`) REFERENCES `city` (`name`))"),
        (.sqlserver, "Violation of UNIQUE KEY constraint 'users_email_key'. Cannot insert duplicate key in object 'users'. The duplicate key value is (bob@example.com).",
         "Violation of UNIQUE KEY constraint 'users_email_key'. Cannot insert duplicate key in object 'users'. The duplicate key value is (VALUE_1)."),
        (.sqlserver, "Conversion failed when converting the varchar value 'Bob' to data type int.",
         "Conversion failed when converting the varchar value 'VALUE_1' to data type int."),
        (.sqlite, "UNIQUE constraint failed: users.email", nil),
        (.sqlite, "table users has 3 columns but 2 values were supplied", nil),
        (.sqlite, "bob@example.com owes 1,200.50 since 2024-01-02", "VALUE_1 owes VALUE_2 since VALUE_3"),
        (nil, "E11000 duplicate key error collection: shop.users index: email_1 dup key: { email: \"bob@example.com\" }",
         "E11000 duplicate key error collection: shop.users index: email_1 dup key: { email: \"VALUE_1\" }"),
        (nil, "HTTP 400: failed to parse field [age] of type [integer] in document with id '17'. Preview of field's value: 'Bob'",
         "HTTP 400: failed to parse field [age] of type [integer] in document with id 'VALUE_1'. Preview of field's value: 'VALUE_2'"),
    ] as [(DriverID?, String, String?)])
    func aValueOnlyTheServerKnowsIsLeftOut(driver: DriverID?, message: String, expected: String?) {
        var mask = makeMask(names: ["users", "name", "email", "city", "age", "users_email_key"], message)
        _ = mask.mask(statement: "SELECT nmae", in: .sql(driver))
        #expect(mask.mask(message: message) == expected ?? message)
    }

    @Test func aValueOfTheStatementHasTheSameWordInTheError() {
        let statement = "INSERT INTO users VALUES ('it''s Ann', 5)"
        var mask = makeMask(names: ["users", "name"], statement)
        #expect(mask.mask(statement: statement, in: .sql(.postgres)) == "INSERT INTO users VALUES ('VALUE_1', VALUE_2)")
        #expect(mask.mask(message: "Key (name)=(it's Ann) already exists.") == "Key (name)=(VALUE_1) already exists.")
        #expect(mask.mask(message: "near 'it''s Ann', 5)' at line 5") == "near 'VALUE_1', VALUE_2)' at line 5")
    }

    /// The user can send the values, and still no password.
    @Test func thePasswordsOfAScriptStayOutWithItsValues() {
        let script = #"db.createUser({ user: "ann", pwd: "hunter2", "apiKey" : 'k9' })"#, bullets = SQLSecretRedactor.mask
        var mask = ValueMask(names: [], avoiding: [], keepsValues: true)
        let text = mask.mask(statement: script, in: .script)
        #expect(text == "db.createUser({ user: \"ann\", pwd: \"\(bullets)\", \"apiKey\" : '\(bullets)' })")
        #expect(mask.mask(message: "user 'ann' exists") == "user 'ann' exists")
        #expect(mask.restore(text, in: .script) == nil)
        #expect(mask.restore("db.dropUser(\"ann\")", in: .script) == "db.dropUser(\"ann\")")
    }

    @Test func aLongErrorIsCutBeforeItIsRead() {
        var mask = makeMask()
        let text = mask.mask(message: "Key (" + String(repeating: "Bob ", count: 100_000))
        #expect(text == "Key (VALUE_1…")
    }

    @Test(arguments: [
        ("SELECT * FROM users WHERE id = VALUE_2 AND name = 'VALUE_1'", "SELECT * FROM users WHERE id = 5 AND name = 'it''s Ann'"),
        ("SELECT VALUE_1", nil), ("SELECT 'VALUE_9'", nil), ("SELECT \"VALUE_1\", 'VALUE_2'", "SELECT \"it''s Ann\", '5'"),
        ("SELECT '\(SQLSecretRedactor.mask)'", nil), ("SELECT VALUE_3 -- VALUE_4\n", nil), ("SELECT 'VALUE_3' /* VALUE_4 */", nil),
        ("SELECT 'VALUE_3' -- VALUE_4\n", "SELECT '1; DROP TABLE users' -- keep */ this\n"),
    ])
    func theValuesArePutBackWhereTheyMeanTheSame(answer: String, expected: String?) {
        let statement = "SELECT 'it''s Ann', 5, '1; DROP TABLE users' -- keep */ this\n"
        var mask = makeMask(statement)
        _ = mask.mask(statement: statement, in: .sql(.postgres))
        #expect(mask.restore(answer, in: .sql(.postgres)) == expected)
    }
}
