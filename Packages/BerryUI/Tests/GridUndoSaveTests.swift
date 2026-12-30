import BerryDriverDynamoDB
@testable import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore
@testable import BerryUI

/// Taking back what a table tab saved last.
@MainActor
@Suite("Undo of the last save")
struct GridUndoSaveTests {
    private static let setup = [
        "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT, score REAL, twice REAL GENERATED ALWAYS AS (score * 2))",
        "INSERT INTO t VALUES (1, 'one', 1.5), (2, 'two', 2.5), (3, 'three', NULL)",
    ]
    private static let names = "SELECT name FROM t ORDER BY id"

    private func undo(_ grid: TableTabState, on session: Session) async {
        await grid.openUndo(session: session)?.value
    }

    @Test func editedColumnsGetTheirEarlierValuesAndNoOther() async throws {
        try await SQLiteGridFixture.with(Self.setup) { fixture in
            let grid = try await fixture.openTable()
            for row in 0..<3 { grid.stageEdit(row: row, column: 1, text: "new") }
            await grid.save(on: fixture.session)
            try await fixture.behindTheGrid("UPDATE t SET score = 9 WHERE id = 2")

            await undo(grid, on: fixture.session)
            let review = try #require(grid.staging.review)
            #expect(review.statements.count == 3)
            #expect(review.leftOut.isEmpty)
            #expect(try await fixture.behindTheGrid(Self.names) == Array(repeating: [.text("new")], count: 3))

            await grid.staging.commitReview()
            #expect(review.error == nil)
            #expect(grid.staging.review == nil)
            #expect(try await fixture.behindTheGrid(Self.names) == [[.text("one")], [.text("two")], [.text("three")]])
            #expect(try await fixture.behindTheGrid("SELECT score FROM t WHERE id = 2") == [[.double(9)]])
            #expect(grid.buffer.rows.map { $0[1] } == [.text("one"), .text("two"), .text("three")])
            #expect(grid.staging.lastSave == nil)
        }
    }

    @Test func aDeletedRowComesBackAndANewOneGoes() async throws {
        try await SQLiteGridFixture.with(Self.setup) { fixture in
            let grid = try await fixture.openTable()
            grid.stageDeleteRows([1])
            grid.addInsertRow()
            grid.stageEdit(row: 3, column: 1, text: "four")
            await grid.save(on: fixture.session)
            #expect(try await fixture.behindTheGrid(Self.names).count == 3)

            await undo(grid, on: fixture.session)
            #expect(grid.staging.review?.leftOut.isEmpty == true)
            await grid.staging.commitReview()
            let rows = try await fixture.behindTheGrid("SELECT * FROM t ORDER BY id")
            #expect(rows == [
                [.int(1), .text("one"), .double(1.5), .double(3)], [.int(2), .text("two"), .double(2.5), .double(5)],
                [.int(3), .text("three"), .null, .null],
            ])
            #expect(grid.buffer.rows.count == 3)
        }
    }

    /// The key of the edited row goes to a new one in the same save.
    @Test func aKeyThatMovedMovesBack() async throws {
        try await SQLiteGridFixture.with(Self.setup) { fixture in
            let grid = try await fixture.openTable()
            grid.stageEdit(row: 0, column: 0, text: "7")
            grid.addInsertRow()
            grid.stageEdit(row: 3, column: 0, text: "1")
            await grid.save(on: fixture.session)
            #expect(grid.applyError == nil)
            await undo(grid, on: fixture.session)
            await grid.staging.commitReview()
            #expect(try await fixture.behindTheGrid(Self.names) == [[.text("one")], [.text("two")], [.text("three")]])
        }
    }

    @Test func aRowChangedSinceIsShownAndNotOverwritten() async throws {
        try await SQLiteGridFixture.with(Self.setup) { fixture in
            let grid = try await fixture.openTable()
            for row in 0..<3 { grid.stageEdit(row: row, column: 1, text: "new") }
            await grid.save(on: fixture.session)
            try await fixture.behindTheGrid("UPDATE t SET name = 'theirs' WHERE id = 1")
            try await fixture.behindTheGrid("DELETE FROM t WHERE id = 3")

            await undo(grid, on: fixture.session)
            let review = try #require(grid.staging.review)
            #expect(review.statements.count == 1)
            #expect(review.leftOut.map(\.name) == ["id = 1", "id = 3"])
            let cell = try #require(review.leftOut.first?.cells.first)
            #expect([cell.column, cell.saved, cell.current, cell.earlier] == ["name", "new", "theirs", "one"])
            await grid.staging.commitReview()
            #expect(try await fixture.behindTheGrid(Self.names) == [[.text("theirs")], [.text("two")]])
        }
    }

    /// The same cells, changed between the review and its commit.
    @Test func aChangeWhileTheReviewIsOpenUndoesNothing() async throws {
        try await SQLiteGridFixture.with(Self.setup) { fixture in
            let grid = try await fixture.openTable()
            grid.stageDeleteRows([1])
            grid.stageEdit(row: 0, column: 1, text: "new")
            await grid.save(on: fixture.session)
            await undo(grid, on: fixture.session)
            try await fixture.behindTheGrid("UPDATE t SET name = 'theirs' WHERE id = 1")
            await grid.staging.commitReview()
            #expect(grid.staging.review?.error?.contains("id = 1") == true)
            #expect(try await fixture.behindTheGrid(Self.names) == [[.text("theirs")], [.text("three")]])
        }
    }

    /// Both spellings of the letter look alike, and `==` takes them as equal.
    @Test func anotherSpellingIsAChange() async throws {
        try await SQLiteGridFixture.with(Self.setup) { fixture in
            let grid = try await fixture.openTable()
            grid.stageEdit(row: 0, column: 1, text: "\u{E9}")
            await grid.save(on: fixture.session)
            try await fixture.behindTheGrid("UPDATE t SET name = 'e' || char(769) WHERE id = 1")
            await undo(grid, on: fixture.session)
            let review = try #require(grid.staging.review)
            #expect(review.statements.isEmpty)
            #expect(review.leftOut.first?.cells.map(\.column) == ["name"])
        }
    }

    /// A NUL ends a statement of SQLite, and none of its literals is infinite.
    @Test func aValueThatCannotBeWrittenIsNamed() async throws {
        let rows = "INSERT INTO t VALUES (4, 'a' || char(0) || 'b', 1), (5, 'five', 9e999), (6, 'e' || char(769), 6)"
        try await SQLiteGridFixture.with(Self.setup + [rows]) { fixture in
            let grid = try await fixture.openTable()
            grid.stageDeleteRows([3, 4, 5])
            await grid.save(on: fixture.session)
            await undo(grid, on: fixture.session)
            let review = try #require(grid.staging.review)
            #expect(review.leftOut.map(\.name) == ["id = 4", "id = 5"])
            #expect(review.leftOut.map { $0.reason.contains("name") } == [true, false])
            #expect(review.leftOut.last?.reason.contains("score") == true)
            await grid.staging.commitReview()
            #expect(try await fixture.behindTheGrid("SELECT id, hex(name) FROM t WHERE id > 3") == [[.int(6), .text("65CC81")]])
        }
    }

    /// The check runs with the statements, not only when the review opens.
    @Test func aRowThatRefersMeanwhileStopsTheUndo() async throws {
        let child = ["CREATE TABLE child (n INTEGER PRIMARY KEY, t_id INTEGER REFERENCES t(id) ON DELETE CASCADE)"]
        try await SQLiteGridFixture.with(Self.setup + child) { fixture in
            for try await _ in fixture.session.connection.execute("PRAGMA foreign_keys = ON") {}
            let grid = try await fixture.openTable()
            grid.stageEdit(row: 0, column: 1, text: "new")
            grid.addInsertRow()
            grid.stageEdit(row: 3, column: 1, text: "four")
            await grid.save(on: fixture.session)
            await undo(grid, on: fixture.session)
            #expect(grid.staging.review?.leftOut.isEmpty == true)
            try await fixture.behindTheGrid("INSERT INTO child VALUES (1, 4)")
            await grid.staging.commitReview()
            #expect(grid.staging.review?.error?.contains("child") == true)
            #expect(try await fixture.behindTheGrid("SELECT t_id FROM child") == [[.int(4)]])
            #expect(try await fixture.behindTheGrid(Self.names) == [[.text("new")], [.text("two")], [.text("three")], [.text("four")]])
        }
    }

    /// It would run with the undo, and the review did not name it.
    @Test func aTriggerMadeWhileTheReviewIsOpenUndoesNothing() async throws {
        try await SQLiteGridFixture.with(Self.setup) { fixture in
            let grid = try await fixture.openTable()
            grid.stageEdit(row: 0, column: 1, text: "new")
            await grid.save(on: fixture.session)
            await undo(grid, on: fixture.session)
            try await fixture.behindTheGrid("CREATE TRIGGER edited AFTER UPDATE ON t BEGIN DELETE FROM t WHERE id = 3; END")
            await grid.staging.commitReview()
            #expect(grid.staging.review?.error != nil)
            #expect(try await fixture.behindTheGrid(Self.names) == [[.text("new")], [.text("two")], [.text("three")]])
            grid.staging.review = nil
            await undo(grid, on: fixture.session)
            #expect(grid.staging.review?.warnings.contains { $0.contains("edited") } == true)
        }
    }

    @Test func aForeignKeyMadeSinceTheSaveCounts() async throws {
        try await SQLiteGridFixture.with(Self.setup) { fixture in
            let grid = try await fixture.openTable()
            grid.addInsertRow()
            grid.stageEdit(row: 3, column: 1, text: "four")
            await grid.save(on: fixture.session)
            try await fixture.behindTheGrid("CREATE TABLE child (n INTEGER PRIMARY KEY, t_id INTEGER REFERENCES t(id))")
            try await fixture.behindTheGrid("INSERT INTO child VALUES (1, 4)")
            await undo(grid, on: fixture.session)
            #expect(grid.staging.review?.leftOut.first?.reason.contains("child") == true)
        }
    }

    /// Its server would then set the reference to NULL.
    @Test func aKeyThatOthersFollowSinceTheSaveStays() async throws {
        try await SQLiteGridFixture.with(Self.setup) { fixture in
            let grid = try await fixture.openTable()
            grid.stageEdit(row: 0, column: 0, text: "7")
            await grid.save(on: fixture.session)
            try await fixture.behindTheGrid("CREATE TABLE child (t_id INTEGER REFERENCES t(id) ON UPDATE SET NULL)")
            await undo(grid, on: fixture.session)
            let review = try #require(grid.staging.review)
            #expect(review.statements.isEmpty)
            #expect(review.leftOut.first?.reason.contains("child") == true)
        }
    }

    /// The catalog could not be read, so nobody knows what the undo would do.
    @Test func withoutTheCatalogNothingIsUndone() async throws {
        try await SQLiteGridFixture.with(Self.setup) { fixture in
            let grid = try await fixture.openTable()
            grid.stageEdit(row: 0, column: 1, text: "new")
            await grid.save(on: fixture.session)
            let unknown: Task<UndoFacts?, Never> = Task { nil }
            await grid.staging.openUndo(on: fixture.session, facts: { unknown }, readAgain: { _ in nil })?.value
            let review = try #require(grid.staging.review)
            #expect(review.statements.isEmpty)
            #expect(!review.canCommit)
            #expect(review.leftOut.count == 1)
            grid.staging.review = nil
            // The offer stays for another try.
            await undo(grid, on: fixture.session)
            #expect(grid.staging.review?.leftOut.isEmpty == true)
        }
    }

    /// The save of an account that can undo none is not offered. One that lost
    /// the permission since is told which.
    @Test func whoMayNotSeeTheCatalogGetsNoOffer() async throws {
        try await SQLiteGridFixture.with(Self.setup) { fixture in
            var limits = RowLimits()
            limits.missingPermission = "VIEW DEFINITION"
            let hidden: UndoFacts? = UndoFacts(table: TableRef(name: "t"), limits: limits)
            let grid = try await fixture.openTable()
            grid.stageEdit(row: 0, column: 1, text: "new")
            grid.staging.openReview(on: fixture.session, facts: Task { hidden }, readAgain: { _ in nil })
            await grid.staging.commitReview()
            #expect(try await fixture.behindTheGrid("SELECT name FROM t WHERE id = 1") == [[.text("new")]])
            #expect(grid.staging.lastSave == nil)

            grid.stageEdit(row: 1, column: 1, text: "new")
            await grid.save(on: fixture.session)
            #expect(grid.staging.lastSave != nil)
            await grid.staging.openUndo(on: fixture.session, facts: { Task { hidden } }, readAgain: { _ in nil })?.value
            let review = try #require(grid.staging.review)
            #expect(review.statements.isEmpty)
            #expect(review.leftOut.map { $0.reason.contains("VIEW DEFINITION") } == [true])
        }
    }

    /// A table of MyISAM keeps the statements before a failure.
    @Test func aTableThatIgnoresRollbackIsNotUndone() async throws {
        try await SQLiteGridFixture.with(Self.setup) { fixture in
            let grid = try await fixture.openTable()
            grid.stageEdit(row: 0, column: 1, text: "new")
            await grid.save(on: fixture.session)
            var limits = RowLimits()
            limits.followsRollback = false
            let facts: UndoFacts? = UndoFacts(table: TableRef(name: "t"), limits: limits)
            await grid.staging.openUndo(on: fixture.session, facts: { Task { facts } }, readAgain: { _ in nil })?.value
            let review = try #require(grid.staging.review)
            #expect(review.statements.isEmpty)
            #expect(review.leftOut.count == 1)
        }
    }

    /// MySQL shows an account only what it has a right on.
    @Test(arguments: [false, true])
    func whatTheCatalogMayHideIsSaid(mayOmitEffects: Bool) async throws {
        try await SQLiteGridFixture.with(Self.setup) { fixture in
            let grid = try await fixture.openTable()
            grid.stageEdit(row: 0, column: 1, text: "new")
            await grid.save(on: fixture.session)
            var limits = RowLimits()
            limits.mayOmitEffects = mayOmitEffects
            let facts: UndoFacts? = UndoFacts(table: TableRef(name: "t"), limits: limits)
            await grid.staging.openUndo(on: fixture.session, facts: { Task { facts } }, readAgain: { _ in nil })?.value
            let review = try #require(grid.staging.review)
            #expect(review.statements.count == 1)
            #expect(review.warnings.count == (mayOmitEffects ? 1 : 0))
        }
    }

    /// The server sets `score` with every edit, unless the statement does.
    @Test(arguments: [false, true])
    func aColumnTheServerSetsIsNamed(isEdited: Bool) async throws {
        try await SQLiteGridFixture.with(Self.setup) { fixture in
            let grid = try await fixture.openTable()
            grid.stageEdit(row: 0, column: 1, text: "new")
            if isEdited { grid.stageEdit(row: 0, column: 2, text: "9") }
            await grid.save(on: fixture.session)
            var limits = RowLimits()
            limits.columnsSetOnUpdate = ["score"]
            let facts: UndoFacts? = UndoFacts(table: TableRef(name: "t"), limits: limits)
            await grid.staging.openUndo(on: fixture.session, facts: { Task { facts } }, readAgain: { _ in nil })?.value
            let review = try #require(grid.staging.review)
            #expect(review.statements.count == 1)
            #expect(review.warnings.contains { $0.contains("score") } == !isEdited)
        }
    }

    /// Undone again, its list would show the same values.
    @Test func anOlderTransactionOfMySQLIsToBeEndedFirst() {
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: .mysql, name: "older"),
            connection: RecordedConnection(matching: .contains), capabilities: Capabilities(transactions: true),
            dialect: SQLiteDialect(), driverDisplayName: "Older", tunnel: nil, recordHistory: false
        )
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let error = RowConflictError(table: TableRef(name: "t"), key: ["id": .int(1)], reason: .missing)
        let alone = undoFailureMessage(error, on: session)
        SessionStateTracker.shared.recordServerTransactionState(.open, sessionID: session.id)
        #expect(undoFailureMessage(error, on: session) != alone)
    }

    /// Taking an added row back deletes it.
    @Test func triggersOfTheUndoAreNamedBeforeItRuns() async throws {
        let trigger = "CREATE TRIGGER gone AFTER DELETE ON t BEGIN SELECT 1; END"
        try await SQLiteGridFixture.with(Self.setup + [trigger]) { fixture in
            let grid = try await fixture.openTable()
            grid.addInsertRow()
            grid.stageEdit(row: 3, column: 1, text: "four")
            await grid.save(on: fixture.session)
            await undo(grid, on: fixture.session)
            let review = try #require(grid.staging.review)
            #expect(review.warnings.filter { $0.contains("gone") }.count == 1)
            await grid.staging.commitReview()
            #expect(try await fixture.behindTheGrid(Self.names).count == 3)
        }
    }

    /// The columns of an added row that the save did not name count too.
    @Test func anAddedRowThatWasUsedSinceStays() async throws {
        try await SQLiteGridFixture.with(Self.setup) { fixture in
            let grid = try await fixture.openTable()
            grid.addInsertRow()
            grid.stageEdit(row: 3, column: 1, text: "four")
            await grid.save(on: fixture.session)
            try await fixture.behindTheGrid("UPDATE t SET score = 1 WHERE id = 4")
            await undo(grid, on: fixture.session)
            let review = try #require(grid.staging.review)
            #expect(review.statements.isEmpty)
            #expect(!review.canCommit)
            #expect(review.leftOut.first?.cells.map(\.column) == ["score", "twice"])
        }
    }

    /// Neither the deleted row nor what was saved of the added one has it.
    @Test func aColumnThatIsNewerThanTheSaveCounts() async throws {
        try await SQLiteGridFixture.with(Self.setup) { fixture in
            let grid = try await fixture.openTable()
            grid.stageDeleteRows([0])
            grid.addInsertRow()
            grid.stageEdit(row: 3, column: 1, text: "four")
            await grid.save(on: fixture.session)
            try await fixture.behindTheGrid("ALTER TABLE t ADD COLUMN paid TEXT")
            try await fixture.behindTheGrid("UPDATE t SET paid = 'yes' WHERE id = 4")
            await undo(grid, on: fixture.session)
            let review = try #require(grid.staging.review)
            #expect(review.statements.isEmpty)
            #expect(review.leftOut.map(\.name) == ["id = 1", "id = 4"])
            #expect(review.leftOut.first?.reason.contains("paid") == true)
            #expect(review.leftOut.last?.cells.map(\.column) == ["paid"])
        }
    }

    @Test func aDeleteThatTookOtherRowsWithItIsRefused() async throws {
        let child = [
            "PRAGMA foreign_keys = ON", "CREATE TABLE child (n INTEGER PRIMARY KEY, t_id INTEGER REFERENCES t(id) ON DELETE CASCADE)",
            "INSERT INTO child VALUES (1, 2)",
        ]
        try await SQLiteGridFixture.with(Self.setup + child) { fixture in
            for try await _ in fixture.session.connection.execute("PRAGMA foreign_keys = ON") {}
            let grid = try await fixture.openTable()
            grid.stageDeleteRows([1, 2])
            await grid.save(on: fixture.session)
            #expect(try await fixture.behindTheGrid("SELECT * FROM child").isEmpty)
            await undo(grid, on: fixture.session)
            let review = try #require(grid.staging.review)
            #expect(review.statements.count == 1)
            #expect(review.leftOut.map(\.name) == ["id = 2"])
            #expect(review.leftOut.first?.reason.contains("child") == true)
        }
    }

    /// Found when the review opens, not by the server when it runs.
    @Test func anAddedRowThatOthersReferToStays() async throws {
        let child = ["CREATE TABLE child (n INTEGER PRIMARY KEY, t_id INTEGER REFERENCES t(id))"]
        try await SQLiteGridFixture.with(Self.setup + child) { fixture in
            let grid = try await fixture.openTable()
            grid.addInsertRow()
            grid.stageEdit(row: 3, column: 1, text: "four")
            await grid.save(on: fixture.session)
            try await fixture.behindTheGrid("INSERT INTO child VALUES (1, 4)")
            await undo(grid, on: fixture.session)
            #expect(grid.staging.review?.leftOut.first?.reason.contains("child") == true)
        }
    }

    @Test func aRowWhoseParentIsGoneStaysDeleted() async throws {
        let setup = [
            "CREATE TABLE parent (id INTEGER PRIMARY KEY)", "INSERT INTO parent VALUES (1), (2)",
            "CREATE TABLE t (id INTEGER PRIMARY KEY, p INTEGER REFERENCES parent(id))", "INSERT INTO t VALUES (1, 1), (2, 2), (3, NULL)",
        ]
        try await SQLiteGridFixture.with(setup) { fixture in
            let grid = try await fixture.openTable()
            grid.stageDeleteRows([0, 1, 2])
            await grid.save(on: fixture.session)
            try await fixture.behindTheGrid("DELETE FROM parent WHERE id = 1")
            await undo(grid, on: fixture.session)
            let review = try #require(grid.staging.review)
            #expect(review.leftOut.map(\.name) == ["id = 1"])
            #expect(review.leftOut.first?.reason.contains("parent") == true)
            await grid.staging.commitReview()
            #expect(try await fixture.behindTheGrid("SELECT id FROM t ORDER BY id") == [[.int(2)], [.int(3)]])
        }
    }

    @Test func triggersOfADeleteRefuseItAndOthersAreNamed() async throws {
        let triggers = [
            "CREATE TABLE log (what TEXT)",
            "CREATE TRIGGER \"on delete\" AFTER DELETE ON t BEGIN INSERT INTO log VALUES ('gone'); END",
            "CREATE TRIGGER edited AFTER UPDATE OF name ON t BEGIN INSERT INTO log VALUES ('edited'); END",
        ]
        try await SQLiteGridFixture.with(Self.setup + triggers) { fixture in
            let grid = try await fixture.openTable()
            grid.stageDeleteRows([1])
            grid.stageEdit(row: 0, column: 1, text: "new")
            await grid.save(on: fixture.session)
            await undo(grid, on: fixture.session)
            let review = try #require(grid.staging.review)
            #expect(review.leftOut.first?.reason.contains("“on delete”") == true)
            // A trigger can be called like a word of the sentence.
            let named = review.warnings.filter { $0.contains("“edited”") }
            #expect(named.count == 2)
            #expect(named.allSatisfy { !$0.contains("on delete") })
        }
    }

    /// The save itself stored something else than the undo would.
    @Test func aTriggerThatStoresOtherValuesUndoesNothing() async throws {
        let trigger = "CREATE TRIGGER loud AFTER UPDATE OF name ON t BEGIN UPDATE t SET name = upper(new.name) WHERE id = new.id; END"
        try await SQLiteGridFixture.with(Self.setup + [trigger]) { fixture in
            let grid = try await fixture.openTable()
            grid.stageEdit(row: 0, column: 1, text: "new")
            await grid.save(on: fixture.session)
            await undo(grid, on: fixture.session)
            await grid.staging.commitReview()
            #expect(grid.staging.review?.error?.contains("name") == true)
            #expect(try await fixture.behindTheGrid("SELECT name FROM t WHERE id = 1") == [[.text("NEW")]])
        }
    }

    /// There is nothing to do then, which the review says.
    @Test func aRowThatATriggerPutBackIsNamed() async throws {
        let trigger = "CREATE TRIGGER kept AFTER UPDATE OF name ON t BEGIN UPDATE t SET name = old.name WHERE id = new.id; END"
        try await SQLiteGridFixture.with(Self.setup + [trigger]) { fixture in
            let grid = try await fixture.openTable()
            grid.stageEdit(row: 0, column: 1, text: "new")
            await grid.save(on: fixture.session)
            await undo(grid, on: fixture.session)
            let review = try #require(grid.staging.review)
            #expect(review.statements.isEmpty)
            #expect(review.leftOut.map(\.name) == ["id = 1"])
        }
    }

    @Test func aRollbackEndsTheOffer() async throws {
        try await SQLiteGridFixture.with(Self.setup) { fixture in
            let controller = TransactionController(session: fixture.session)
            let grid = try await fixture.openTable()
            #expect(await controller.begin(session: fixture.session))
            grid.stageEdit(row: 0, column: 1, text: "new")
            await grid.save(on: fixture.session)
            #expect(grid.staging.lastSave != nil)
            #expect(await controller.rollback(session: fixture.session))
            grid.transactionRolledBack(session: fixture.session)
            #expect(grid.staging.lastSave == nil)
        }
    }

    /// One write is asked about, several take the typed name, as in a save.
    @Test func productionAsksAsForAnyWrite() async throws {
        try await SQLiteGridFixture.with(Self.setup, isProduction: true) { fixture in
            let grid = try await fixture.openTable()
            grid.stageEdit(row: 0, column: 1, text: "new")
            await grid.save(on: fixture.session)
            await undo(grid, on: fixture.session)
            let one = try #require(grid.staging.review)
            #expect(one.question != nil)
            #expect(one.expectedName == nil)
            #expect(try await fixture.behindTheGrid(Self.names).first == [.text("new")])
            await grid.staging.commitReview()
            #expect(try await fixture.behindTheGrid(Self.names).first == [.text("one")])

            grid.stageEdit(row: 0, column: 1, text: "first")
            grid.stageEdit(row: 1, column: 1, text: "second")
            await grid.save(on: fixture.session)
            await undo(grid, on: fixture.session)
            let several = try #require(grid.staging.review)
            #expect(several.expectedName == "shop")
            #expect(!several.canCommit)
            #expect(several.commit() == nil)
            let saved: [[BerryValue]] = [[.text("first")], [.text("second")], [.text("three")]]
            #expect(try await fixture.behindTheGrid(Self.names) == saved)
            await grid.staging.commitReview()
            let before: [[BerryValue]] = [[.text("one")], [.text("two")], [.text("three")]]
            #expect(try await fixture.behindTheGrid(Self.names) == before)
        }
    }

    /// Nothing is read for a save that is not kept.
    @Test func aLargeSaveIsNamedAndNotKept() async throws {
        let rows = (1...600).map { "(\($0), 'x')" }.joined(separator: ", ")
        let setup = ["CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)", "INSERT INTO t VALUES \(rows)"]
        try await SQLiteGridFixture.with(setup) { fixture in
            let grid = try await fixture.openTable()
            grid.stageDeleteRows(Array(0..<600))
            await grid.save(on: fixture.session)
            #expect(grid.staging.lastSave?.rows.allSatisfy { $0.obstacle == .tooLarge && $0.cells.isEmpty } == true)
        }
    }

    /// The rows a, b and c on an engine without transactions.
    private func withoutTransactions(_ body: @MainActor (SQLiteGridFixture, Session, TableTabState) async throws -> Void) async throws {
        let setup = [
            "CREATE TABLE t (id TEXT PRIMARY KEY, name TEXT CHECK (name <> 'bad'))",
            "INSERT INTO t VALUES ('a', 'old'), ('b', 'old'), ('c', 'old')",
        ]
        try await SQLiteGridFixture.with(setup) { fixture in
            let session = Session(
                id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: .libsql, name: "partial"),
                connection: fixture.session.connection, capabilities: DynamoDBDriver.capabilities, dialect: OneByOneDialect(),
                driverDisplayName: "One by one", tunnel: nil, recordHistory: false
            )
            defer { SessionStateTracker.shared.forget(sessionID: session.id) }
            let grid = TableTabState(object: SchemaObject(kind: .table, name: "t"))
            grid.load(session: session, catalog: SchemaCatalog(session: session))
            await grid.buffer.waitUntilFinished()
            for _ in 0..<60_000 where !grid.detailLoaded { try await Task.sleep(for: .milliseconds(1)) }
            try #require(grid.detailLoaded)
            try await body(fixture, session, grid)
        }
    }

    /// The statements before the failure stay saved, and only those are taken
    /// back, each only over the value that was saved.
    @Test func afterAPartialSaveOnlySavedRowsAreUndone() async throws {
        try await withoutTransactions { fixture, session, grid in
            for (row, text) in ["new", "bad", "new"].enumerated() { grid.stageEdit(row: row, column: 1, text: text) }
            await grid.save(on: session)
            #expect(grid.pendingCount == 2)
            grid.discard()

            await undo(grid, on: session)
            let review = try #require(grid.staging.review)
            #expect(review.leftOut.isEmpty)
            #expect(review.statements.map(\.sql) == [#"UPDATE "t" SET "name" = 'old' WHERE "id" = 'a' AND "name" = 'new'"#])
            await grid.staging.commitReview()
            #expect(try await fixture.behindTheGrid(Self.names) == Array(repeating: [.text("old")], count: 3))
        }
    }

    /// The rows are undone from the last to the first, and the second fails.
    @Test func afterAPartialUndoTheRestCanBeUndone() async throws {
        try await withoutTransactions { fixture, session, grid in
            for row in 0..<3 { grid.stageEdit(row: row, column: 1, text: "new") }
            await grid.save(on: session)
            let trigger = "BEFORE UPDATE ON t WHEN old.id = 'b' BEGIN SELECT RAISE(ABORT, 'no'); END"
            try await fixture.behindTheGrid("CREATE TRIGGER refused \(trigger)")
            await undo(grid, on: session)
            await grid.staging.commitReview()
            #expect(grid.applyError != nil)
            #expect(try await fixture.behindTheGrid(Self.names) == [[.text("new")], [.text("new")], [.text("old")]])

            try await fixture.behindTheGrid("DROP TRIGGER refused")
            await undo(grid, on: session)
            #expect(grid.staging.review?.leftOut.isEmpty == true)
            #expect(grid.staging.review?.statements.count == 2)
            await grid.staging.commitReview()
            #expect(try await fixture.behindTheGrid(Self.names) == Array(repeating: [.text("old")], count: 3))
        }
    }

    /// No statement can say that the added row has nothing more than what was
    /// saved, nor that the deleted one was as it had been read.
    @Test func withoutATransactionOnlyEditsAreUndone() async throws {
        try await withoutTransactions { fixture, session, grid in
            grid.stageEdit(row: 0, column: 1, text: "new")
            grid.stageDeleteRows([1])
            grid.addInsertRow()
            grid.stageEdit(row: 3, column: 0, text: "d")
            await grid.save(on: session)
            #expect(grid.applyError == nil)
            await undo(grid, on: session)
            let review = try #require(grid.staging.review)
            #expect(review.statements.map(\.sql) == [#"UPDATE "t" SET "name" = 'old' WHERE "id" = 'a' AND "name" = 'new'"#])
            #expect(Set(review.leftOut.map(\.name)) == ["id = b", "id = d"])
            await grid.staging.commitReview()
            #expect(try await fixture.behindTheGrid("SELECT * FROM t ORDER BY id") == [
                [.text("a"), .text("old")], [.text("c"), .text("old")], [.text("d"), .null],
            ])
        }
    }

    @Test(arguments: [
        ("CREATE TRIGGER a DELETE ON t BEGIN SELECT 1; END", "DELETE"),
        ("create trigger if not exists main.\"insert on\" /* update */ instead of update of a, b on t begin end", "UPDATE"),
        ("CREATE TEMP TRIGGER [a b] -- c\n BEFORE INSERT ON t BEGIN END", "INSERT"), ("nonsense", ""),
    ])
    func theEventOfATriggerIsRead(sql: String, event: String) {
        #expect(SQLiteSchemaDump.event(ofTrigger: sql) == event)
    }
}

@MainActor
@Suite("Undo pictures", .enabled(if: ViewSnapshot.folder != nil), .serialized)
struct GridUndoPictures {
    @Test func reviewAndStatusBar() async throws {
        let setup = [
            "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT, score REAL)",
            "INSERT INTO t VALUES (1, 'one', 1.5), (2, 'two', 2.5), (3, 'three', NULL), (4, 'four', 4)",
            "CREATE TABLE child (n INTEGER PRIMARY KEY, t_id INTEGER REFERENCES t(id) ON DELETE CASCADE)", "INSERT INTO child VALUES (1, 4)",
            "CREATE TRIGGER edited AFTER UPDATE ON t BEGIN SELECT 1; END",
        ]
        try await SQLiteGridFixture.with(setup) { fixture in
            let grid = try await fixture.openTable()
            for row in 0..<2 { grid.stageEdit(row: row, column: 1, text: "a new name") }
            grid.stageEdit(row: 1, column: 2, text: "7")
            grid.stageDeleteRows([2, 3])
            await grid.save(on: fixture.session)
            for width in [900, 460] {
                try await ViewSnapshot.write("undo-grid-\(width)", size: CGSize(width: width, height: 220), settle: .milliseconds(400), GridWindow.tab(of: grid))
            }
            try await fixture.behindTheGrid("UPDATE t SET name = 'a name that somebody else gave it', score = 9 WHERE id = 2")
            await grid.openUndo(session: fixture.session)?.value
            let review = try #require(grid.staging.review)
            try await ViewSnapshot.write("undo-review", size: CGSize(width: 720, height: 520), settle: .milliseconds(400), ReviewChangesSheet(model: review))
        }
    }
}

/// SQLite's language on a connection without transactions.
private struct OneByOneDialect: SQLDialect {
    private let base = SQLiteDialect()
    var transactions: TransactionDialect { .none }

    func quoteIdentifier(_ identifier: String) -> String { base.quoteIdentifier(identifier) }
    func limitClause(_ limit: Int) -> String { base.limitClause(limit) }
    func stringLiteral(_ s: String) -> String { base.stringLiteral(s) }
    func plainQuotedString(_ s: String) -> String { base.plainQuotedString(s) }
    func likePattern(_ value: String, match: LikeMatch) -> LikePattern? { base.likePattern(value, match: match) }
    func nullSafeEquals(_ column: String, _ value: BerryValue, catalogType: String?) -> String? {
        base.nullSafeEquals(column, value, catalogType: catalogType)
    }
}
