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
         "SELECT \"VALUE_1\", \"VALUE_2\" FROM \"Order Items\" WHERE a = \"VALUE_3\" AND b IN (\"VALUE_4\")"),
        ("SELECT * FROM t WHERE email = ann@example.com", .postgres, "SELECT * FROM t WHERE email = VALUE_1"),
        ("SELECT $$Ann$$, $q$Lee$q$", .postgres, "SELECT $$VALUE_1$$, $q$VALUE_2$q$"),
        ("DO $$ BEGIN PERFORM f('Ann'); END $$", .postgres, "DO $$VALUE_1$$"),
        ("SELECT [a] FROM t WHERE b = 'Ann", .sqlserver, "SELECT [a] FROM t WHERE b = VALUE_1"),
        ("SELECT * FROM t WHERE id IN (1, 2, 3, 4, 5, 6, 7, 8, -9)", .sqlite, "SELECT * FROM t WHERE id IN (VALUE_1)"),
        ("SELECT 'VALUE_1', 'b'", .sqlite, "SELECT 'XVALUE_1', 'XVALUE_2'"),
    ] as [(String, DriverID, String)])
    func theLiteralsOfAStatementAreLeftOut(statement: String, driver: DriverID, expected: String) {
        #expect(masked(statement, .sql(driver), names: ["Order Items", "a", "b", "c", "id", "name", "email"]) == expected)
    }

    /// What is wrong is most often a name, so a word stays where only a name
    /// can stand, and nowhere else.
    @Test(arguments: [
        ("SELCT nmae, u.emial AS mail FROM usres u JOIN app.ctiy c ON u.id = c.id ORDER BY aeg", .postgres, nil),
        ("SELECT * FROM users WHERE nmae = 5", .postgres, "SELECT * FROM users WHERE VALUE_1 = VALUE_2"),
        ("SELECT users.nmae FROM users WHERE users.aeg > 5", .mysql, "SELECT users.nmae FROM users WHERE users.aeg > VALUE_1"),
        ("INSERT INTO usres (emial, aeg) VALUES (NULL, DEFAULT)", .sqlite, nil),
        ("UPDATE usres SET emial = NULL, aeg = lower(id)", .sqlite, nil),
        ("SELECT TOP 5 nmae FROM [usres] WHERE id IS NOT NULL", .sqlserver, "SELECT TOP VALUE_1 nmae FROM [usres] WHERE id IS NOT NULL"),
        ("CREATE TABLE IF NOT EXISTS shop.itmes (id int PRIMARY KEY, nmae text, city int REFERENCES ctiy (id))", .postgres, nil),
        ("CREATE INDEX by_nmae ON usres (nmae)", .postgres, nil),
        ("WITH x AS (SELECT id FROM usres), y AS (SELECT 1) SELECT count(*) FROM x, y", .postgres,
         "WITH x AS (SELECT id FROM usres), y AS (SELECT VALUE_1) SELECT count(*) FROM x, y"),
        ("SELECT Ann FROM users WHERE id = Grant OR id = Ann(1)", .postgres, "SELECT Ann FROM users WHERE id = VALUE_1 OR id = Ann(VALUE_2)"),
        ("SELECT substring(id FROM Ann) FROM users", .postgres, "SELECT substring(id FROM VALUE_1) FROM users"),
    ] as [(String, DriverID, String?)])
    func aNameStaysWhereOnlyANameCanStand(statement: String, driver: DriverID, expected: String?) {
        #expect(masked(statement, .sql(driver), names: ["users", "id"]) == expected ?? statement)
    }

    /// Nothing tells any more what is inside the quotes.
    @Test(arguments: [
        ("INSERT INTO people (name) VALUES ('O'Brien')", .postgres, "INSERT INTO people (name) VALUES (VALUE_1"),
        ("INSERT INTO people (name) VALUES (5, 'O'Brien', 'D'Arcy')", .mysql, "INSERT INTO people (name) VALUES (VALUE_1, VALUE_2"),
        ("SELECT \"id\" FROM \"people\" WHERE id = 'the boys' room'", .postgres, "SELECT \"id\" FROM \"people\" WHERE id = VALUE_1"),
        ("INSERT INTO people VALUES ('C:\\', 'Ann Lee')", .mysql, "INSERT INTO people VALUES (VALUE_1"),
        ("SELECT id /*!50000 , Ann */ FROM people", .mysql, "SELECT id VALUE_1"),
        ("{\"collection\": \"people\", \"filter\": {\"name\": \"O\"Brien\", \"id\": 5}}", nil,
         "{\"collection\": VALUE_1"),
        ("db.people.find({ name: 'O'Brien' })", nil, "db.people.find({ name: VALUE_1"),
    ] as [(String, DriverID?, String)])
    func aQuoteThatDoesNotCloseEndsTheStatement(statement: String, driver: DriverID?, expected: String) {
        let language = driver.map { ValueMask.Language.sql($0) } ?? .script
        var mask = makeMask(names: ["id"], statement)
        #expect(mask.mask(statement: statement, in: language) == expected)
        #expect(mask.rest.map { expected.hasSuffix($0) } == true)
        #expect(mask.restore(expected, in: language) == nil)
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
        #expect(masked(script, .script, names: ["city"]) == expected)
        var mask = makeMask(names: ["city"], script)
        let text = mask.mask(statement: script, in: .script)
        #expect(mask.restore(text, in: .script) == script)
    }

    @Test(arguments: [
        (.postgres, "duplicate key value violates unique constraint \"users_email_key\"", nil),
        (.postgres, "Key (email)=(bob@example.com) already exists.", "Key (email)=(VALUE_1) already exists."),
        (.postgres, "Key (email, city)=(Bob, Hà (Nội)) already exists.", "Key (email, city)=(VALUE_1) already exists."),
        (.postgres, "Failing row contains (7, null, Bob Ray, 2024-01-02).", "Failing row contains (VALUE_1)."),
        (.postgres, "invalid input syntax for type integer: \"Bob\"", "invalid input syntax for type integer: \"VALUE_1\""),
        (.postgres, "invalid input syntax for type integer: \"a\" Bob\"", "invalid input syntax for type integer: \"VALUE_1\" VALUE_2\""),
        (.postgres, "value too long for type character varying(10)", nil),
        (.postgres, "column \"nmae\" does not exist", nil),
        (.postgres, "function lenght(integer) does not exist", "function VALUE_1(integer) does not exist"),
        (.postgres, "Perhaps you meant to reference the column \"users.name\".", nil),
        (.postgres, "COPY users, line 3, column email: \"bob\"", "COPY users, line 3, column email: \"VALUE_1\""),
        (.mysql, "Duplicate entry 'bob@example.com' for key 'users.users_email_key'",
         "Duplicate entry 'VALUE_1' for key 'users.users_email_key'"),
        (.mysql, "Duplicate entry 'O'Brien' for key 'users.name'", "Duplicate entry 'VALUE_1'VALUE_2' for key 'users.name'"),
        (.mysql, "Duplicate entry 'the boys' room' for key 'users.name'", "Duplicate entry 'VALUE_1' VALUE_2' for key 'users.name'"),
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
        (.sqlite, "bob@example.com owes 1,200.50 since 2024-01-02", "VALUE_1,VALUE_2"),
        (nil, "E11000 duplicate key error collection: shop.users index: email_1 dup key: { email: \"bob@example.com\" }",
         "E11000 duplicate key error collection: VALUE_1.users index: VALUE_2 dup key: { email: \"VALUE_3\" }"),
        (nil, "User: arn:aws:iam::123456789012:user/ann is not authorized since 2024-01-02T10:11:12Z for 64af00c2e1b2",
         "User: VALUE_1 is not authorized VALUE_2 for VALUE_3"),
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
        #expect(mask.mask(message: "near 'it''s Ann', 5)' at line 5") == "near 'VALUE_3VALUE_4' at line 5")
        #expect(mask.mask(message: "near 'users VALUES (5, Ann)' at line 5") == "near 'users VALUES (VALUE_2, VALUE_5)' at line 5")
    }

    @Test func theValuesStayWhenTheyAreToGoAlong() {
        let statement = "SELECT 'O'Brien', 5"
        var mask = ValueMask(names: [], avoiding: [], keepsValues: true)
        #expect(mask.mask(statement: statement, in: .sql(.postgres)) == statement)
        #expect(mask.mask(message: "near 'Brien'") == "near 'Brien'")
    }

    @Test(arguments: [
        ("CREATE USER ann", true), ("alter /* x */ role ann with superuser", true), ("CREATE USER ann IDENTIFIED BY 'x'", true),
        ("SET PASSWORD = 'x'", true), ("CREATE SECRET s (TYPE s3)", true), ("CREATE LOGIN ann", true), ("DROP SERVER s", true),
        ("SELECT * FROM t WHERE api_key = 'x'", true), ("SELECT pgp_sym_decrypt(a, 'x') FROM t", true), ("PRAGMA key = 'x'", true),
        ("SELECT dblink('postgresql://ann:x@db/shop')", true), ("OPEN MASTER KEY", true), ("ATTACH DATABASE 'a.db' AS a KEY 'x'", true),
        ("db.auth('ann', 'x')", true), ("db.changeUserPassword('ann', 'x')", true), ("db.createUser({ user: 'ann' })", true),
        ("db.grantRolesToUser('ann', [])", true), ("{\"filter\": {\"accessToken\": \"x\"}}", true),
        ("SELECT name FROM users WHERE id = 5", false), ("SELECT author, key FROM books", false), ("db.users.find({ role: 5 })", false),
        ("CREATE TABLE city (id int PRIMARY KEY)", false),
    ])
    func aStatementAboutSecretsIsKnown(statement: String, expected: Bool) {
        #expect(ValueMask.isAboutSecrets(statement) == expected)
    }

    // MARK: Any statement

    /// Pseudorandom, the same in every run.
    private struct Dice: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state ^ (state >> 29)
        }
    }

    /// Parts of the values, none of which may be sent.
    private static let secrets = ["zqann", "zqlee", "deadbeef", "3f2504e0", "4f89", "918273", "e1827", "9182", "64af00c2", "18t27"]
    private static let written = [
        "'Zqann'", "'O'Zqann'", "'Zqann's Zqlee'", "'the Zqann' Zqlee'", "'it's select Zqann from Zqlee, Zqann'", "'it''s Zqann'", "'Zqann",
        "'Zqann\\'", "'Zqann\\'s Zqlee'", "'Zqann; Zqlee'", "'Zqann\n''Zqlee'", "\"Zqann\"", "\"Zqann Zqlee\"", "\"Zqann \"Zqlee\"\"", "Zqann",
        "Zqann Zqlee", "zqann@zqlee.com", "0xDEADBEEF", "9e1827", "1_000_9182", "-918273.5", "918273",
        "3f2504e0-4f89-41d3-9a0c-0305e82c3301", "'3f2504e0-4f89-41d3-9a0c-0305e82c3301'", "2024-09-18T27:11:12Z", "64af00c2e1b2c3d4",
    ]
    private static let writtenInSQL = [
        "E'Zqann\\'Zqlee'", "N'Zqann'", "x'DEADBEEF'", "_utf8mb4'Zqann'", "$$Zqann$$", "$t$it's Zqann$t$", "/* Zqann */ 918273",
        "-- Zqann 'Zqlee\n 5", "# Zqann\n 5", "/*! Zqann */ 5", "`Zqann`", "[Zqann]", "'Zqann' 'Zqlee'", "'Zqann'::text", "DATE 'Zqann'",
        "lower('Zqann')", "lower(\"Zqann\")", "'a' || \"Zqann\"", "(SELECT 'Zqann')", "$1 + Zqann", "@Zqann",
    ]
    private static let writtenInScripts = [
        "\"$Zqann1\"", "\"$2b$10$Zqann\"", "`Zqann`", "/Zqann/i", "// Zqann\n 5", "/* Zqann */ 5", "ObjectId(\"64af00c2e1b2\")", "[\"Zqann\", Zqlee]",
        "\"Zq\\\"Zqann\"", "{ $eq: \"Zqann\" }", "\"Zqann\" + Zqlee", "Zqann.Zqlee()", "Zqann, Zqlee",
    ]
    private static let statements = [
        "INSERT INTO people (name, age) VALUES (?, ?)", "INSERT INTO people (name, age) VALUES (?, 1), (?, ?), (?, 2)", "INSERT INTO people VALUES (?)",
        "SELECT * FROM people WHERE name = ?", "SELECT name FROM people p WHERE p.name BETWEEN ? AND ? ORDER BY name LIMIT 5",
        "SELECT * FROM people WHERE name IN (?, ?) OR age > ?", "UPDATE people SET name = ?, age = ? WHERE id = ?",
        "SELECT CASE WHEN name = ? THEN ? ELSE ? END FROM people", "SELECT name || ? FROM people", "SELECT lower(?), age FROM people",
        "SELECT * FROM people WHERE name LIKE ? GROUP BY age", "INSERT INTO people SELECT ?, ?", "CALL archive(?, ?)", "EXEC archive ?, ?",
        "SELECT name FROM people WHERE name <> ? UNION SELECT name FROM people WHERE age = ?", "DELETE FROM people WHERE name = ? AND age != ?",
        "CREATE USER ann IDENTIFIED BY ?", "ALTER TABLE people ADD COLUMN city text DEFAULT ?",
    ]
    private static let scripts = [
        "db.people.find({ name: ?, age: { $gt: ? } }).limit(5)", "db.people.insertMany([{ name: ?, age: ? }, { index: ? }])", "db.auth(?, ?)",
        "db.people.updateOne({ _id: ? }, { $set: { pwd: ?, collection: ? } })", "db.people.aggregate([{ $match: { a: ? } }, { $limit: ? }])",
        "{\"op\": \"search\", \"collection\": \"people\", \"filter\": {\"name\": ?, \"age\": ?}}",
        "{\"index\": \"people\", \"query\": {\"terms\": {\"name\": [?, ?]}}, \"size\": ?}",
    ]
    /// `?` is a part of the statement or a value in it.
    private static let errors = [
        "syntax error at or near \"?\"", "column \"?\" does not exist", "Key (name)=(?) already exists.", "Failing row contains (5, ?, null).",
        "invalid input syntax for type integer: \"?\"", "unterminated quoted string at or near \"?\"",
        "You have an error in your SQL syntax; check the manual that corresponds to your MySQL server version for the right syntax to use near '?' at line 1",
        "Duplicate entry '?' for key 'people.name'", "Incorrect integer value: '?' for column 'age' at row 1", "Unknown column '?' in 'where clause'",
        "Incorrect syntax near '?'.", "Conversion failed when converting the varchar value '?' to data type int.",
        "Unclosed quotation mark after the character string '?'.", "near \"?\": syntax error", "unrecognized token: \"?\"", "no such column: ?",
        "failed to parse field [age] of type [integer]. Preview of field's value: '?'", "Unexpected token ? in JSON at position 12",
        "E11000 duplicate key error collection: people index: name_1 dup key: { name: \"?\" }", "? is not authorized",
    ]

    private func fill(_ template: String, with values: [String], _ dice: inout Dice) -> String {
        var parts = template.components(separatedBy: "?")
        var text = parts.removeFirst()
        for part in parts { text += (values.randomElement(using: &dice) ?? "") + part }
        return text
    }

    private func check(_ statement: String, _ language: ValueMask.Language, _ dice: inout Dice) {
        var mask = makeMask(names: ["people", "name", "age", "city", "id"], statement)
        var sent = [mask.mask(statement: statement, in: language)]
        let scalars = Array(statement)
        for _ in 0..<4 {
            let start = Int.random(in: 0..<scalars.count, using: &dice), end = Int.random(in: start...scalars.count, using: &dice)
            let bare = ["Zqann", "O'Zqann", "Zqann Zqlee", "Zqann 'n' Zqlee", "Zqann, (Zqlee)", "zqann@zqlee.com", "0xDEADBEEF", "a \"Zqann\" b"]
            let text = fill(Self.errors.randomElement(using: &dice) ?? "", with: bare + [String(scalars[start..<end]), String(scalars[start...])], &dice)
            sent.append(mask.mask(message: text))
        }
        for text in sent {
            let found = Self.secrets.filter(text.lowercased().contains)
            #expect(found.isEmpty, "\(language): \(statement)\n\(text)")
        }
    }

    @Test(arguments: [DriverID.postgres, .mysql, .sqlserver, .sqlite, .libsql, .dynamodb, nil])
    func noValueOfAnyStatementStays(driver: DriverID?) {
        var dice = Dice(state: 41)
        for template in Self.statements {
            for value in Self.written + Self.writtenInSQL { check(template.replacingOccurrences(of: "?", with: value), .sql(driver), &dice) }
            for _ in 0..<60 { check(fill(template, with: Self.written + Self.writtenInSQL, &dice), .sql(driver), &dice) }
        }
    }

    @Test func noValueOfAnyScriptStays() {
        var dice = Dice(state: 43)
        for template in Self.scripts {
            for value in Self.written + Self.writtenInScripts { check(template.replacingOccurrences(of: "?", with: value), .script, &dice) }
            for _ in 0..<200 { check(fill(template, with: Self.written + Self.writtenInScripts, &dice), .script, &dice) }
        }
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
