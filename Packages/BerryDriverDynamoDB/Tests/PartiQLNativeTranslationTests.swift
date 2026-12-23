import BerryDriverKit
import Foundation
import Testing

@testable import BerryDriverDynamoDB

@Suite("PartiQLNativeTranslation — grid/ChangeSet PartiQL shapes → native item API")
struct PartiQLNativeTranslationTests {
    // MARK: scanTable

    @Test func gridUnfilteredUnsortedPageIsAScan() {
        // The exact text TableTabState.reload sends: limitClause is a no-op,
        // which leaves a trailing space.
        let sql = PartiQLDialect().select(
            from: TableRef(name: "Music"), whereClause: nil, orderBy: nil, limit: 1000
        )
        #expect(PartiQLNativeTranslation.scanTable(sql) == "Music")
    }

    @Test func scanTableNamesAreUnquotedExactly() {
        #expect(PartiQLNativeTranslation.scanTable(#"SELECT * FROM "a""b""#) == #"a"b"#)
        #expect(PartiQLNativeTranslation.scanTable(#"SELECT * FROM "my.table-1""#) == "my.table-1")
        #expect(PartiQLNativeTranslation.scanTable(#"select * from "Music""#) == "Music")
    }

    @Test(arguments: [
        PartiQLDialect().select(
            from: TableRef(name: "Music"), whereClause: #""Artist" = 'Acme'"#, orderBy: nil, limit: 1000
        ),
        PartiQLDialect().select(
            from: TableRef(name: "Music"), whereClause: nil, orderBy: ("Artist", false), limit: 1000
        ),
        #"SELECT "Artist" FROM "Music""#,
        #"SELECT * FROM "Music"."ByAlbum""#,
        "SELECT * FROM Music",
        #"SELECT * FROM "Music"; DELETE FROM "Music" WHERE "Artist" = 'a'"#,
        #"SELECT * FROM "Music"#,
    ])
    func anythingButAPlainSelectStarIsNotAScan(sql: String) {
        #expect(PartiQLNativeTranslation.scanTable(sql) == nil)
    }

    // MARK: write — literals rendered by PartiQLDialect.literal

    @Test(arguments: [
        (BerryValue.text("O'Brien; DROP TABLE x"), DynamoDBScalar.string("O'Brien; DROP TABLE x")),
        (.text(#"Hello, (World) = "x""#), .string(#"Hello, (World) = "x""#)),
        (.int(42), .number("42")),
        (.int(-7), .number("-7")),
        (.double(1.5), .number("1.5")),
        (.double(1e20), .number("1e+20")),
        (.decimal("12345678901234567890.123456789"), .number("12345678901234567890.123456789")),
        (.bool(true), .bool(true)),
        (.bool(false), .bool(false)),
        (.null, .null),
        // An edited M/L cell (shown as .json) is stored as an S string by the
        // PartiQL path today; the native path must store the same thing.
        (.json(#"{"a":1}"#), .string(#"{"a":1}"#)),
    ])
    func updateLiteralRendersBackToTheSameScalar(value: BerryValue, expected: DynamoDBScalar) {
        let sql = #"UPDATE "Music" SET "Awards" = \#(PartiQLDialect().literal(value)) WHERE "Artist" = 'Acme'"#
        #expect(PartiQLNativeTranslation.write(sql) == .update(
            table: "Music", key: ["Artist": .string("Acme")], values: ["Awards": expected]
        ))
    }

    // MARK: write — ChangeSet statement shapes

    @Test func updateWithCompositeKey() {
        let sql = #"UPDATE "Music" SET "Awards" = 1 WHERE "Artist" = 'Acme' AND "SongTitle" = 'Hit'"#
        #expect(PartiQLNativeTranslation.write(sql) == .update(
            table: "Music",
            key: ["Artist": .string("Acme"), "SongTitle": .string("Hit")],
            values: ["Awards": .number("1")]
        ))
    }

    /// Two edited attributes of one item, as `PartiQLDialect.setClause`
    /// writes them. One named twice is not the app's and stays PartiQL.
    @Test func updateOfSeveralAttributes() {
        let clause = PartiQLDialect().setClause([("Status", .text("live")), ("Awards", .int(2))])
        #expect(clause == #"SET "Status" = 'live' SET "Awards" = 2"#)
        let write = PartiQLNativeTranslation.write(#"UPDATE "Music" \#(clause) WHERE "Artist" = 'Acme'"#)
        #expect(write == .update(
            table: "Music", key: ["Artist": .string("Acme")],
            values: ["Status": .string("live"), "Awards": .number("2")]
        ))
        #expect(PartiQLNativeTranslation.write(
            #"UPDATE "Music" SET "a" = 1 SET "a" = 2 WHERE "Artist" = 'Acme'"#
        ) == nil)
    }

    @Test func insertInChangeSetShape() {
        let sql = #"INSERT INTO "Music" ("Artist", "Awards", "SongTitle") VALUES ('Acme', 10, 'Hit')"#
        #expect(PartiQLNativeTranslation.write(sql) == .insert(
            table: "Music",
            item: ["Artist": .string("Acme"), "Awards": .number("10"), "SongTitle": .string("Hit")]
        ))
    }

    /// The statement a new grid row runs as is the one DynamoDB takes, so it
    /// needs no rewriting on the way, and it can be sent as `PutItem`.
    @Test func aGridInsertIsWrittenInTheServersForm() {
        let sql = PartiQLDialect().insertStatement(into: TableRef(name: "Music"), values: [
            ("Artist", .text("O'Brien")), ("a\"b", .null), ("Awards", .int(10)), ("Live", .bool(true)),
        ])
        #expect(sql == #"INSERT INTO "Music" VALUE {'Artist': 'O''Brien', 'a"b': NULL, 'Awards': 10, 'Live': TRUE}"#)
        #expect(PartiQLInsertRewriter.rewrite(sql) == sql)
        #expect(PartiQLNativeTranslation.write(sql) == .insert(
            table: "Music",
            item: ["Artist": .string("O'Brien"), "a\"b": .null, "Awards": .number("10"), "Live": .bool(true)]
        ))
    }

    /// A quote followed by a combining mark is one `Character`, which does
    /// not equal the quote. The lexer reads quotes by Unicode scalar, the
    /// way the dialect writes them, so a doubled quote before a mark is one
    /// quote of the value and the `,` and `)` after it stay inside it.
    @Test func quotesBeforeACombiningMarkStayInsideTheirLiterals() throws {
        let dialect = PartiQLDialect()
        let column = "c\"\u{0301}", value = "x'\u{0301}, y)"
        let sql = "INSERT INTO \"Music\" (\(dialect.quoteIdentifier(column)), \"Artist\")"
            + " VALUES (\(dialect.literal(.text(value))), 'Acme')"
        let write = try #require(PartiQLNativeTranslation.write(sql))
        guard case .insert(let table, let item) = write else {
            Issue.record("expected an insert, got \(write)")
            return
        }
        #expect(table == "Music")
        #expect(item.count == 2)
        #expect(item["Artist"] == .string("Acme"))
        let stored = try #require(item.first { Array($0.key.utf8) == Array(column.utf8) }?.value)
        guard case .string(let text) = stored else {
            Issue.record("expected a string, got \(stored)")
            return
        }
        #expect(Array(text.utf8) == Array(value.utf8))
    }

    /// An opening quote followed by a combining mark is one `Character`, so
    /// a lexer over `Character` reads it as part of a bare word and then
    /// finds the quotes unbalanced. Read by Unicode scalar, the quote opens
    /// the name or string.
    @Test func aNameOrValueStartingWithACombiningMarkIsRead() throws {
        let sql = "INSERT INTO \"Music\" (\"\u{0301}k\", \"Artist\") VALUES ('\u{0301}x', 'Acme')"
        let write = try #require(PartiQLNativeTranslation.write(sql))
        #expect(write == .insert(
            table: "Music", item: ["\u{0301}k": .string("\u{0301}x"), "Artist": .string("Acme")]
        ))
    }

    @Test func deleteInChangeSetShape() {
        let sql = #"DELETE FROM "Music" WHERE "Artist" = 'Acme' AND "SongTitle" = 'Hit'"#
        #expect(PartiQLNativeTranslation.write(sql) == .delete(
            table: "Music", key: ["Artist": .string("Acme"), "SongTitle": .string("Hit")]
        ))
    }

    @Test(arguments: [
        // Binary has no PartiQL literal; the PartiQL error must surface, not an S of hex.
        #"UPDATE "Music" SET "Blob" = \#(PartiQLDialect().literal(.bytes(Data([0xde, 0xad])))) WHERE "Artist" = 'a'"#,
        // A bare word that is not a number is not a valid N.
        #"UPDATE "Music" SET "Score" = inf WHERE "Artist" = 'a'"#,
        #"DELETE FROM "Music" WHERE "Artist" IS NULL"#,
        #"DELETE FROM "Music" WHERE "Artist" = NULL"#,
        #"DELETE FROM "Music" WHERE "Artist" = 'a' AND "Artist" = 'b'"#,
        #"DELETE FROM "Music" WHERE "Artist" = 'a' RETURNING ALL OLD *"#,
        #"DELETE FROM "Music" WHERE "Artist" = 'a'; DELETE FROM "Music" WHERE "Artist" = 'b'"#,
        #"UPDATE "Music" SET "a" = 1, "b" = 2 WHERE "Artist" = 'x'"#,
        #"UPDATE "Music" SET "a" = 'x WHERE "Artist" = 'y'"#,
        #"INSERT INTO "Music" VALUE {'a': 'x', 'a': 'y'}"#,
        #"INSERT INTO "Music" VALUE {'a': ['x']}"#,
        #"INSERT INTO "Music" VALUE {"a": 'x'}"#,
        #"INSERT INTO "Music" VALUE {}"#,
        #"INSERT INTO "Music" VALUE {'a': 'x'} RETURNING ALL OLD *"#,
        #"INSERT INTO "Music" ("a", "b") VALUES ('x')"#,
        #"INSERT INTO "Music" ("a", "a") VALUES ('x', 'y')"#,
        #"INSERT INTO "Music" () VALUES ()"#,
        #"SELECT * FROM "Music""#,
    ])
    func untranslatableWritesReturnNil(sql: String) {
        #expect(PartiQLNativeTranslation.write(sql) == nil)
    }

    @Test func eachWriteNamesTheIAMActionThatGuardsIt() {
        #expect(NativeWrite.insert(table: "t", item: [:]).partiQLAction == .insert)
        #expect(NativeWrite.update(table: "t", key: [:], values: ["c": .null]).partiQLAction == .update)
        #expect(NativeWrite.delete(table: "t", key: [:]).partiQLAction == .delete)
    }
}

@Suite("NativeWriteRequest — native bodies keep PartiQL semantics")
struct NativeWriteRequestTests {
    private func body(_ request: NativeWriteRequest, equals expected: [String: Any]) -> Bool {
        NSDictionary(dictionary: request.body).isEqual(to: expected)
    }

    @Test func insertBecomesPutItemThatRefusesAnExistingKey() throws {
        let request = try NativeWriteRequest.make(
            for: .insert(table: "Music", item: [
                "Artist": .string("Acme"), "Awards": .number("10"), "Note": .null, "Live": .bool(true),
            ]),
            partitionKey: "Artist"
        )
        #expect(request.operation == .putItem)
        #expect(body(request, equals: [
            "TableName": "Music",
            "Item": [
                "Artist": ["S": "Acme"], "Awards": ["N": "10"], "Note": ["NULL": true], "Live": ["BOOL": true],
            ],
            "ConditionExpression": "attribute_not_exists(#pk)",
            "ExpressionAttributeNames": ["#pk": "Artist"],
        ]))
    }

    @Test func insertWithoutPartitionKeyThrowsInsteadOfDroppingTheCondition() {
        #expect(throws: DriverError.self) {
            try NativeWriteRequest.make(
                for: .insert(table: "Music", item: ["Artist": .string("a")]), partitionKey: nil
            )
        }
    }

    @Test func updateBecomesConditionalUpdateItemWithPlaceholders() throws {
        // "Status" is a DynamoDB reserved word, so it may only appear through #c.
        let request = try NativeWriteRequest.make(
            for: .update(
                table: "Music",
                key: ["SongTitle": .string("Hit"), "Artist": .string("Acme")],
                values: ["Status": .string("live")]
            ),
            partitionKey: nil
        )
        #expect(request.operation == .updateItem)
        #expect(body(request, equals: [
            "TableName": "Music",
            "Key": ["Artist": ["S": "Acme"], "SongTitle": ["S": "Hit"]],
            "UpdateExpression": "SET #c0 = :v0",
            "ConditionExpression": "attribute_exists(#k)",
            "ExpressionAttributeNames": ["#c0": "Status", "#k": "Artist"],
            "ExpressionAttributeValues": [":v0": ["S": "live"]],
        ]))
    }

    @Test func updateOfSeveralAttributesSetsThemInOneRequest() throws {
        let request = try NativeWriteRequest.make(
            for: .update(
                table: "Music", key: ["Artist": .string("Acme")],
                values: ["Status": .string("live"), "Awards": .number("2")]
            ),
            partitionKey: nil
        )
        #expect(body(request, equals: [
            "TableName": "Music",
            "Key": ["Artist": ["S": "Acme"]],
            "UpdateExpression": "SET #c0 = :v0, #c1 = :v1",
            "ConditionExpression": "attribute_exists(#k)",
            "ExpressionAttributeNames": ["#c0": "Awards", "#c1": "Status", "#k": "Artist"],
            "ExpressionAttributeValues": [":v0": ["N": "2"], ":v1": ["S": "live"]],
        ]))
    }

    @Test func deleteBecomesDeleteItemByFullKey() throws {
        let request = try NativeWriteRequest.make(
            for: .delete(table: "Music", key: ["Artist": .string("Acme"), "SongTitle": .string("Hit")]),
            partitionKey: nil
        )
        #expect(request.operation == .deleteItem)
        #expect(body(request, equals: [
            "TableName": "Music",
            "Key": ["Artist": ["S": "Acme"], "SongTitle": ["S": "Hit"]],
        ]))
    }

    @Test func partitionKeyIsTheHashEntryOfKeySchema() {
        let table: [String: Any] = ["KeySchema": [
            ["AttributeName": "SongTitle", "KeyType": "RANGE"],
            ["AttributeName": "Artist", "KeyType": "HASH"],
        ]]
        #expect(NativeWriteRequest.partitionKey(ofDescribedTable: table) == "Artist")
        #expect(NativeWriteRequest.partitionKey(ofDescribedTable: [:]) == nil)
    }

    @Test func operationsTargetTheDynamoDBJSONProtocol() {
        #expect(NativeWriteOperation.putItem.target == "DynamoDB_20120810.PutItem")
        #expect(NativeWriteOperation.updateItem.target == "DynamoDB_20120810.UpdateItem")
        #expect(NativeWriteOperation.deleteItem.target == "DynamoDB_20120810.DeleteItem")
    }
}
