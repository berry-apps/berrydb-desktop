import AppKit
import BerryDriverKit
import BerryDriverSQLite
import Foundation
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryUI

/// Searches that a test answers when it wants to.
@MainActor
private final class HeldSearches {
    private(set) var asked: [(text: String, shown: [String])] = []
    /// Of the last search.
    private(set) var news: ReferenceNews?
    private var waiting: [CheckedContinuation<ReferencedTable.Page, any Error>] = []

    func search(_ text: String, _ shown: [String], _ news: ReferenceNews) async throws -> ReferencedTable.Page {
        asked.append((text, shown))
        self.news = news
        return try await withCheckedThrowingContinuation { waiting.append($0) }
    }

    /// Answers the last search, and the ones before it as cancelled.
    func answer(_ result: Result<ReferencedTable.Page, any Error>) {
        let last = waiting.popLast()
        for earlier in waiting { earlier.resume(throwing: CancellationError()) }
        waiting = []
        last?.resume(with: result)
    }
}

@MainActor
@Suite("Choosing the row a foreign key refers to")
struct ReferenceListTests {
    private static func table(_ columns: [String] = ["customer_id"]) throws -> ReferencedTable {
        let target = TableRef(database: "crm", name: "customers")
        let key = ForeignKeyConstraint(
            source: TableRef(database: "shop", name: "orders"), target: target, ordinal: 0,
            pairs: columns.map { ForeignKeyConstraint.Pair(column: $0, referencedColumn: "r_" + $0) }, isEnforced: true, isValidated: true
        )
        let names = columns.map { "r_" + $0 } + ["name", "email", "note"]
        let infos = names.map { ColumnInfo(name: $0, declaredType: "text", isNullable: true, defaultValue: nil, isPrimaryKey: false) }
        return try #require(ReferencedTable(key, by: "customer_id", detail: TableDetail(ref: target, columns: infos, indexes: [], foreignKeys: [])))
    }

    private static let page = ReferencedTable.Page(rows: [
        .init(key: [.int(5)], shown: [.text("Anna")]), .init(key: [.int(7)], shown: [.text("Joanna"), .null]),
    ])

    private struct Opened {
        let model: CellInputModel
        let searches: HeldSearches
        let staged: Staged
    }

    @MainActor
    private final class Staged {
        var answers: [CellInputModel.Answer] = []
        var chosen: [[String]] = []
        var closes = 0
    }

    private func open(
        _ columns: [String] = ["customer_id"], type: String = "bigint", values: [BerryValue] = [.int(7)], hasTransaction: Bool = false
    ) throws -> Opened {
        let searches = HeldSearches(), staged = Staged()
        let table = try Self.table(columns)
        let source = ReferenceSource(
            tableName: "tenants", table: { table }, rows: { _, text, _, shown, news in try await searches.search(text, shown, news) },
            chosenColumns: { _ in nil }, choose: { staged.chosen.append($1) }, hasOpenTransaction: { hasTransaction },
            schema: "shop", pause: .zero, onClose: { staged.closes += 1 }
        )
        let input = ColumnInput(catalogType: type, driver: .postgres, isNullable: true)
        let model = CellInputModel(
            column: "customer_id", input: input.input, opened: values.last?.displayString, takesNull: true,
            references: ReferenceList(source, input: input) { _ in values }
        ) { answer in
            staged.answers.append(answer)
            return nil
        }
        return Opened(model: model, searches: searches, staged: staged)
    }

    private func answer(_ opened: Opened, to text: String, _ result: Result<ReferencedTable.Page, any Error>) async throws {
        try await GridWindow.untilShown { opened.searches.asked.last?.text == text }
        opened.searches.answer(result)
        try await GridWindow.untilShown { opened.model.references?.isSearching == false }
    }

    private func marked(_ opened: Opened) -> String? { opened.model.choices.first { $0.id == opened.model.marked }?.label }

    @Test func theFirstPageMarksWhatTheCellHolds() async throws {
        let opened = try open()
        try await answer(opened, to: "", .success(Self.page))
        #expect(opened.model.choices.map(\.label) == ["NULL", "5 · Anna", "7 · Joanna"])
        #expect(marked(opened) == "7 · Joanna")
        #expect(opened.searches.asked.map(\.shown) == [["name", "email"]])
        // It is what the cell has.
        #expect(opened.model.accept() && opened.staged.answers.isEmpty)
        opened.model.move(by: -1)
        #expect(opened.model.accept() && opened.staged.answers == [.key(["customer_id": .int(5)])])
    }

    @Test func aNameFindsTheRow() async throws {
        let opened = try open()
        opened.model.search = "ann"
        #expect(opened.model.marked == nil)
        // Return waits for the rows, and a click elsewhere takes nothing.
        #expect(!opened.model.accept() && opened.model.isWaiting)
        #expect(opened.model.finish() && opened.staged.answers.isEmpty)
        try await answer(opened, to: "ann", .success(Self.page))
        #expect(marked(opened) == "5 · Anna" && opened.model.choices.count == 2)
        #expect(opened.model.accept() && opened.staged.answers == [.key(["customer_id": .int(5)])])
    }

    @Test func aTypedKeyNeedsNoSearch() async throws {
        let opened = try open()
        try await answer(opened, to: "", .success(Self.page))
        #expect(opened.model.references?.tableName == "crm.customers")
        opened.model.search = "99"
        #expect(marked(opened) == L("Use “\("99")”"))
        #expect(opened.model.finish() && opened.staged.answers == [.text("99")])
        try await answer(opened, to: "99", .failure(SideReadTimedOut()))
        #expect(opened.model.references?.problem?.contains("customers") == true)
        #expect(opened.model.accept() && opened.staged.answers == [.text("99"), .text("99")])
    }

    /// The part of a name is no key, though the column could hold it.
    @Test func aTextIsOnlyTakenForAKeyWhenItIsChosen() async throws {
        let opened = try open(type: "text")
        var isAcceptedAgain = false
        opened.model.search = "ann"
        #expect(!opened.model.accept())
        opened.model.whenFound = { isAcceptedAgain = true }
        try await answer(opened, to: "ann", .success(ReferencedTable.Page()))
        #expect(!isAcceptedAgain && marked(opened) == L("Use “\("ann")”"))
        #expect(opened.model.finish() && opened.staged.answers.isEmpty)
        #expect(opened.model.accept() && opened.staged.answers == [.text("ann")])
    }

    @Test func returnBeforeTheRowsTakesTheFirstOfThem() async throws {
        let opened = try open(type: "text")
        opened.model.search = "ann"
        var isAcceptedAgain = false
        opened.model.whenFound = { isAcceptedAgain = opened.model.accept() }
        try await answer(opened, to: "ann", .success(Self.page))
        #expect(isAcceptedAgain && opened.staged.answers == [.key(["customer_id": .int(5)])])
    }

    // MARK: The row of a typed key

    private static let anna = ReferencedTable.Page(rows: Array(page.rows.prefix(1)), exactCount: 1)

    /// Types a key and gives its row, while the names are still searched.
    private func openWithKey() async throws -> Opened {
        let opened = try open()
        opened.model.search = "5"
        try await GridWindow.untilShown { opened.searches.asked.last?.text == "5" }
        await opened.searches.news?.keyFound(Self.anna)
        #expect(opened.model.references?.isSearching == true && !opened.model.isWaiting)
        #expect(marked(opened) == "5 · Anna")
        return opened
    }

    @Test func theRowOfAKeyIsTakenWhileTheNamesAreSearched() async throws {
        for leaves in [true, false] {
            let opened = try await openWithKey()
            #expect(leaves ? opened.model.finish() : opened.model.accept())
            #expect(opened.staged.answers == [.key(["customer_id": .int(5)])])
            try await answer(opened, to: "5", .success(Self.anna))
        }
    }

    /// The rows found by a name come after it, and the line that was chosen
    /// meanwhile stays.
    @Test func theNamesMoveNoMark() async throws {
        let opened = try await openWithKey()
        opened.model.move(by: -1)
        #expect(marked(opened) == L("Use “\("5")”"))
        try await answer(opened, to: "5", .success(ReferencedTable.Page(rows: Self.page.rows, exactCount: 1)))
        #expect(opened.model.choices.map(\.label) == [L("Use “\("5")”"), "5 · Anna", "7 · Joanna"])
        #expect(marked(opened) == L("Use “\("5")”"))
    }

    @Test func theRowOfAKeyStaysWithoutTheNames() async throws {
        for error in [SidePlanRefused.noConnection, SideReadTimedOut(), nil] as [(any Error)?] {
            let opened = try await openWithKey()
            if let error {
                try await answer(opened, to: "5", .failure(error))
            } else {
                opened.model.stopSearch()
                opened.searches.answer(.success(Self.page))
            }
            #expect(opened.model.references?.page == Self.anna && opened.model.references?.problem != nil)
            if error is SidePlanRefused {
                let text = L("BerryDB got no further connection to search “\("crm.customers")” by name. A key can still be typed.")
                #expect(opened.model.references?.problem == text)
            }
            #expect(marked(opened) == "5 · Anna")
            #expect(opened.model.accept() && opened.staged.answers == [.key(["customer_id": .int(5)])])
        }
    }

    @Test func returnBeforeTheRowOfAKeyDoesNotWaitForTheNames() async throws {
        let opened = try open(type: "text")
        opened.model.search = "5"
        #expect(!opened.model.accept() && opened.model.isWaiting)
        var isAcceptedAgain = false
        opened.model.whenFound = { isAcceptedAgain = opened.model.accept() }
        try await GridWindow.untilShown { opened.searches.asked.last?.text == "5" }
        await opened.searches.news?.keyFound(Self.anna)
        #expect(isAcceptedAgain && opened.staged.answers == [.key(["customer_id": .int(5)])])
        try await answer(opened, to: "5", .success(Self.anna))
        #expect(opened.staged.answers.count == 1)
    }

    /// The news of a search comes after another text was typed.
    @Test func theRowOfAnEarlierKeyIsNotShown() async throws {
        let opened = try open()
        opened.model.search = "5"
        try await GridWindow.untilShown { opened.searches.asked.last?.text == "5" }
        let news = try #require(opened.searches.news)
        opened.model.search = "57"
        await news.keyFound(Self.anna)
        #expect(opened.model.isWaiting && opened.model.references?.page.rows.isEmpty == true)
        try await answer(opened, to: "57", .success(ReferencedTable.Page()))
        #expect(marked(opened) == L("Use “\("57")”"))
    }

    @Test func aListThatIsGoneGivesItsConnectionUp() async throws {
        let opened = try open()
        try await answer(opened, to: "", .success(Self.page))
        #expect(opened.staged.closes == 0)
        opened.model.references?.close()
        #expect(opened.staged.closes == 1)
    }

    @Test func theListSaysThatItWaitsForItsTurn() async throws {
        let opened = try open()
        opened.model.search = "ann"
        try await GridWindow.untilShown { opened.searches.asked.last?.text == "ann" }
        opened.searches.news?.waits(true)
        try await GridWindow.untilShown { opened.model.references?.isWaitingForTurn == true }
        try await answer(opened, to: "ann", .success(Self.page))
        #expect(opened.model.references?.isWaitingForTurn == false)
    }

    @Test func aStoppedSearchLeavesTheText() async throws {
        let opened = try open()
        opened.model.search = "ann"
        try await GridWindow.untilShown { opened.searches.asked.last?.text == "ann" }
        opened.model.stopSearch()
        #expect(opened.model.references?.isSearching == false && opened.model.references?.problem != nil)
        // The rows of a search that was stopped come too late.
        opened.searches.answer(.success(Self.page))
        opened.model.search = "12"
        #expect(opened.model.accept() && opened.staged.answers == [.text("12")])
        try await answer(opened, to: "12", .success(ReferencedTable.Page()))
    }

    /// Two tenants have a customer 5.
    @Test func theRestOfTheRowDecidesBetweenEqualKeys() async throws {
        let opened = try open(["tenant", "customer_id"], values: [.int(2), .int(7)])
        let rows = (1...2).map { ReferencedTable.Row(key: [.int($0), .int(5)], shown: [.text("T\($0)")]) }
        opened.model.search = "5"
        #expect(!opened.model.accept())
        try await answer(opened, to: "5", .success(ReferencedTable.Page(rows: rows, exactCount: 2)))
        #expect(marked(opened) == "2, 5 · T2")
        #expect(opened.model.accept() && opened.staged.answers == [.key(["tenant": .int(2), "customer_id": .int(5)])])
    }

    @Test func otherColumnsAreRememberedAndSearched() async throws {
        let opened = try open()
        try await answer(opened, to: "", .success(Self.page))
        opened.model.references?.setShown("note", true)
        opened.model.references?.setShown("name", false)
        try await GridWindow.untilShown { opened.searches.asked.last?.shown == ["email", "note"] }
        #expect(opened.staged.chosen == [["name", "email", "note"], ["email", "note"]])
        opened.searches.answer(.success(Self.page))
        #expect(opened.model.references?.note == nil)
        let inTransaction = try open(hasTransaction: true)
        #expect(inTransaction.model.references?.note != nil)
        try await answer(inTransaction, to: "", .success(Self.page))
    }

    // MARK: In the grid

    private static let setup = [
        "CREATE TABLE customers (tenant INTEGER, id INTEGER, name TEXT, PRIMARY KEY (tenant, id))",
        "INSERT INTO customers VALUES (1, 5, 'Anna'), (2, 5, 'Bert'), (2, 9, 'Cleo')",
        """
        CREATE TABLE orders (no INTEGER PRIMARY KEY, tenant INTEGER, customer INTEGER, note TEXT,
        FOREIGN KEY (tenant, customer) REFERENCES customers (tenant, id))
        """,
        "INSERT INTO orders VALUES (1, 1, 5, 'x')",
    ]

    private func sideReads() -> PlanRouter {
        PlanRouter(
            readOnly: ReadOnlyConnections(purpose: .plan, driverType: { _ in SQLiteDriver.self }, clock: .unhurried),
            plain: PlanConnections(driverType: { _ in SQLiteDriver.self })
        )
    }

    private func readings() -> PlanConnections { PlanConnections(purpose: .reading, driverType: { _ in SQLiteDriver.self }) }

    private static func source(
        for grid: TableTabState, on session: Session, through router: PlanRouter, readings: PlanConnections
    ) -> ReferenceSource {
        let catalog = SchemaCatalog(session: session), orders = grid.object.ref
        return ReferenceSource(
            tableName: "customers", table: { try await catalog.referencedTable(by: "customer", of: orders) },
            rows: { table, text, current, shown, news in
                var table = table
                table.readingLane = .init(connections: readings, turns: ServerTurns())
                return try await table.rows(
                    matching: text, current: current, showing: shown, on: session, through: router, timeout: .seconds(600),
                    onKeyFound: news.keyFound, onWait: news.waits
                )
            },
            chosenColumns: { _ in nil }, choose: { _, _ in }, hasOpenTransaction: { false }, pause: .zero
        )
    }

    /// The user's transaction is open, and holds a row the search cannot see.
    @Test func aRowFillsAllCellsOfTheKeyInOneStep() async throws {
        try await SQLiteGridFixture.with(Self.setup, recordHistory: true, namesFile: true) { fixture in
            let grid = try await fixture.openTable("orders"), session = fixture.session
            let router = sideReads(), readings = readings()
            for sql in ["BEGIN", "INSERT INTO customers VALUES (3, 1, 'Dora')"] {
                for try await _ in session.connection.execute(sql) {}
            }
            let source = Self.source(for: grid, on: session, through: router, readings: readings)
            try await GridWindow.show(grid, references: { _ in source }) { _, table in
                let open = try #require(table.onOpenCell)
                open(0, 2)
                let input = try #require(CellInputPopover.open)
                try await GridWindow.untilShown { input.model.references?.isSearching == false }
                #expect(input.model.references?.problem == nil)
                #expect(input.model.choices.map(\.label) == ["NULL", "1, 5 · Anna", "2, 5 · Bert", "2, 9 · Cleo"])
                input.model.search = "cle"
                #expect(input.handle(36) && input.model.isWaiting)
                try await GridWindow.untilShown { grid.pendingCount > 0 }
                #expect(grid.displayValue(row: 0, column: 1) == .int(2) && grid.displayValue(row: 0, column: 2) == .int(9))
                #expect(grid.previewStatements(session: session).count == 1)
                grid.staging.undo()
                #expect(grid.pendingCount == 0)
            }
            let referenced = try #require(try await source.table())
            let recorded = try await HistoryRecorder.statements(of: session, control: "SELECT 1") {
                let page = try await source.rows(referenced, "cle", [], ["name"], ReferenceNews(keyFound: { _ in }, waits: { _ in }))
                #expect(page.rows.count == 1)
            }
            #expect(Set(recorded) == ["SELECT 1"])
            for try await _ in session.connection.execute("ROLLBACK") {}
            await router.closeAll()
            await readings.closeAll()
        }
    }

    /// The grid is read again under an open list, and the row is gone.
    @Test func theListOutlivesItsRow() async throws {
        try await SQLiteGridFixture.with(Self.setup, namesFile: true) { fixture in
            let grid = try await fixture.openTable("orders"), session = fixture.session
            let router = sideReads(), readings = readings()
            let source = Self.source(for: grid, on: session, through: router, readings: readings)
            try await GridWindow.show(grid, references: { _ in source }) { _, table in
                let open = try #require(table.onOpenCell)
                open(0, 2)
                let input = try #require(CellInputPopover.open)
                try await GridWindow.untilShown { input.model.references?.isSearching == false }
                grid.buffer.consume(QueryService.execute("SELECT * FROM orders WHERE no = 0", on: session, recordHistory: false))
                try await GridWindow.untilShown { grid.buffer.state == .complete && grid.buffer.rowCount == 0 }
                let references = try #require(input.model.references), row = try #require(references.page.rows.first)
                #expect(references.isCurrent(row))
                input.close(.cancelled)
            }
            await router.closeAll()
            await readings.closeAll()
        }
    }
}
