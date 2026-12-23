import BerryDriverKit
import Foundation
import Testing

@testable import BerryCore
@testable import BerryUI

/// What text typed or pasted into a grid becomes, and what is left staged
/// when a cell gets its stored value back.
@MainActor
@Suite("Typed cell text", .serialized)
struct TypedCellTextTests {
    /// A table whose row 0 holds NULL in the column `v` of type `type`.
    private func withNull(_ type: String, _ body: @MainActor (SQLiteGridFixture, TableTabState) async throws -> Void) async throws {
        try await SQLiteGridFixture.with([
            "CREATE TABLE t (id INTEGER PRIMARY KEY, v \(type))", "INSERT INTO t VALUES (1, NULL)",
        ]) { fixture in try await body(fixture, try await fixture.openTable()) }
    }

    /// Types `text` over the NULL and into a new row.
    private func typed(_ text: String, into table: TableTabState) -> [BerryValue?] {
        table.stageEdit(row: 0, column: 1, text: text)
        table.addInsertRow()
        table.stageEdit(row: 1, column: 1, text: text)
        return [0, 1].map { table.displayValue(row: $0, column: 1) }
    }

    @Test(arguments: ["TEXT", "varchar(20)", "character varying(20)", "NVARCHAR", "citext", "json", "uuid", "String (S)"])
    func digitsStayTextInAColumnThatIsNotANumber(type: String) async throws {
        for text in ["00123", "1e5", "7", "1.50", "+84"] {
            try await withNull(type.replacingOccurrences(of: "(S)", with: "")) { _, table in
                #expect(typed(text, into: table) == [.text(text), .text(text)], "\(type) \(text)")
            }
        }
    }

    @Test func leadingZerosReachTheTable() async throws {
        try await withNull("TEXT") { fixture, table in
            _ = typed("00123", into: table)
            await table.save(on: fixture.session)
            #expect(table.applyError == nil)
            let stored = try await fixture.behindTheGrid("SELECT v FROM t")
            #expect(stored == [[.text("00123")], [.text("00123")]])
        }
    }

    /// A number keeps every digit: `Double` has about 16.
    @Test(arguments: [
        ("integer", "00123", BerryValue.int(123)), ("INT UNSIGNED", "7", .int(7)), ("tinyint(1)", "1", .int(1)),
        ("integer", "7.5", .text("7.5")), ("bigint unsigned", "18446744073709551615", .text("18446744073709551615")),
        ("decimal(20,4)", "1234567890123456.7891", .decimal("1234567890123456.7891")),
        ("numeric", "12", .int(12)), ("double precision", "1e5", .decimal("1e5")), ("real", "1e999", .text("1e999")),
        ("real", "nan", .text("nan")), ("integer", "abc", .text("abc")), ("integer", "", .text("")),
    ])
    func aNumberColumnTakesNumbers(type: String, text: String, value: BerryValue) async throws {
        try await withNull(type) { _, table in
            #expect(typed(text, into: table) == [value, value])
        }
    }

    /// Nothing says what such a column holds, so a number is taken only when
    /// it is written back as it was typed.
    @Test(arguments: ["", "ANY", "sql_variant", "bit"])
    func aColumnWithoutATypeLosesNothing(type: String) async throws {
        for (text, value) in [
            ("7", BerryValue.int(7)), ("-7.5", .double(-7.5)), ("00123", .text("00123")), ("1e5", .text("1e5")),
            ("1.50", .text("1.50")), ("+84", .text("+84")), ("0101", .text("0101")),
        ] {
            try await withNull(type) { _, table in #expect(typed(text, into: table) == [value, value], "\(text)") }
        }
    }

    // MARK: Paste

    @Test func pastedDigitsStayText() async throws {
        try await withNull("TEXT") { _, table in
            table.pasteRows("2\t00123\r\n3\t1e5\r\n")
            #expect(table.insertedRows == [
                [.value(.text("2")), .value(.text("00123"))], [.value(.text("3")), .value(.text("1e5"))],
            ])
        }
    }

    @Test func aPastedNumberIsANumberWhereTheServerConvertsNothing() async throws {
        try await withNull("Number") { _, table in
            table.pasteRows("2\t42\n3\tx")
            #expect(table.insertedRows.map { $0[1] } == [.value(.int(42)), .value(.text("x"))])
        }
    }

    /// The rows are staged for review, so what is missing from them is said
    /// before anything is saved.
    @Test func pastedValuesBeyondTheLastColumnAreNotDroppedSilently() async throws {
        try await withNull("TEXT") { _, table in
            table.pasteRows("2\ta\t\n3\tb\tlost\n4\tc\tlost")
            #expect(table.insertedRows.count == 3)
            #expect(table.editError?.contains("2") == true)
            table.pasteRows("5\td\t")
            #expect(table.editError == nil)
        }
    }

    /// Everything after the quote would become one value.
    @Test func aPasteWithAnOpenQuoteIsRefused() async throws {
        try await withNull("TEXT") { _, table in
            table.pasteRows("2\ta\n3\t\"b\n4\tc")
            #expect(table.insertedRows.isEmpty)
            #expect(table.editError?.contains("2") == true)
        }
    }

    // MARK: Taking a change back

    private func withRow(_ body: @MainActor (SQLiteGridFixture, TableTabState) async throws -> Void) async throws {
        try await SQLiteGridFixture.with([
            "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT, n INTEGER, empty TEXT)",
            "INSERT INTO t VALUES (1, 'one', 5, NULL)",
        ]) { fixture in try await body(fixture, try await fixture.openTable()) }
    }

    @Test func typingTheStoredValueTakesTheChangeBack() async throws {
        try await withRow { fixture, table in
            table.stageEdit(row: 0, column: 1, text: "two")
            table.stageEdit(row: 0, column: 2, text: "6")
            table.stageEdit(row: 0, column: 1, text: "one")
            #expect(table.displayValue(row: 0, column: 1) == nil)
            #expect(table.previewStatements(session: fixture.session)
                == [#"UPDATE "t" SET "n" = 6 WHERE "id" = 1 AND "n" = 5"#])
            table.stageNull(row: 0, column: 2)
            table.stageEdit(row: 0, column: 2, text: "05")
            #expect(table.pendingCount == 0)
            #expect(table.pendingDisplay.isEmpty)
            #expect(!table.holdsBackLoadingMore)
        }
    }

    /// NULL has no text to type, so the menu item takes it back.
    @Test func settingAStoredNullAgainTakesTheChangeBack() async throws {
        try await withRow { _, table in
            table.stageEdit(row: 0, column: 3, text: "x")
            table.stageNull(row: 0, column: 3)
            #expect(table.pendingCount == 0)
            #expect(table.displayValue(row: 0, column: 3) == nil)
        }
    }

    /// These are typed as the text the grid shows, which is not their value.
    @Test func theShownTextOfAStoredValueTakesTheChangeBack() async throws {
        let stored: [BerryValue] = [
            .timestamp(Date(timeIntervalSince1970: 1_710_113_400.5), hasTimezone: false),
            .date(DateComponents(year: 2024, month: 2, day: 29)), .uuid(UUID()), .json(#"{"a": 1}"#),
            .unknown(raw: Data("sad".utf8), typeName: "mood"), .bytes(Data(count: 200)),
        ]
        for value in stored {
            let buffer = ResultBuffer()
            buffer.consume(AsyncThrowingStream { continuation in
                continuation.yield(.columns(["id", "v"].map { ColumnMeta(name: $0, declaredType: "") }))
                continuation.yield(.rows([[.int(1), value]]))
                continuation.finish()
            })
            await buffer.waitUntilFinished()
            let staging = GridEditStaging()
            staging.open(ChangeSet(table: TableRef(name: "t"), pkColumns: ["id"]), pkColumns: ["id"], buffer: buffer)
            staging.stageNull(row: 0, column: 1)
            #expect(staging.pendingCount == 1)
            staging.stageEdit(row: 0, column: 1, text: try #require(value.displayString))
            #expect(staging.pendingCount == 0, "\(value)")
            #expect(staging.editError == nil, "\(value)")
        }
    }
}
