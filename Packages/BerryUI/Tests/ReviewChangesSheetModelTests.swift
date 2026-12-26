import BerryDriverKit
import BerryDriverTestKit
import Foundation
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryUI

@MainActor
@Suite("ReviewChangesSheetModel")
struct ReviewChangesSheetModelTests {
    private static let setup = [
        "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT CHECK (name <> 'bad'))",
        "INSERT INTO t VALUES (1, 'one'), (2, 'two')",
    ]

    /// A review with more warnings and a longer error than the sheet has room
    /// for, after a part of it was applied.
    static func crowded(on session: Session) async -> ReviewChangesSheetModel {
        var dependents: [ColumnDependent] = []
        for outcome in [ColumnDependent.Outcome.removed, .refused, .unsettled, .broken] {
            for kind in ColumnDependent.Kind.allCases {
                for isCertain in [true, false] {
                    dependents.append(ColumnDependent(
                        column: "legacy_code", kind: kind, name: "orders_\(kind.rawValue)", outcome: outcome, isCertain: isCertain
                    ))
                }
            }
        }
        let uses = RemovedColumnUses(table: TableRef(database: "shop", name: "orders"), column: "legacy_code", dependents: dependents)
        let removal = PlannedStatement(
            sql: #"ALTER TABLE "shop"."orders" DROP COLUMN "legacy_code""#,
            risks: [.columnUsed(uses), .valuesConverted(column: "total"), .tableRewritten]
        )
        let line = "The server refused a statement because another object still uses the column that it removes."
        let message = Array(repeating: line, count: 12).joined(separator: "\n")
        let model = ReviewChangesSheetModel(
            statements: [removal], changesSchema: true, session: session, keepsPart: { true }
        ) { _ in message }
        model.typedName = model.expectedName ?? ""
        await model.commit()?.value
        return model
    }

    /// The list of statements takes the room that is left, so it has none
    /// before the buttons lose theirs.
    @Test func manyWarningsAndALongErrorLeaveRoomForTheStatements() async throws {
        try await SQLiteGridFixture.with(Self.setup, isProduction: true) { fixture in
            let model = await Self.crowded(on: fixture.session)
            #expect(model.warnings.count > 10 && model.error != nil && model.isPartlyApplied)

            let host = NSHostingView(rootView: ReviewChangesSheet(model: model))
            let frame = CGRect(x: 0, y: 0, width: 720, height: 520)
            let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.contentView = nil }

            @MainActor func scrollViews(in view: NSView) -> [NSScrollView] {
                var found: [NSScrollView] = []
                if let scrollView = view as? NSScrollView { found.append(scrollView) }
                for child in view.subviews { found += scrollViews(in: child) }
                return found
            }
            // The statements go from edge to edge, the other two do not.
            @MainActor func heights() -> (statements: CGFloat, others: [CGFloat]) {
                host.layoutSubtreeIfNeeded()
                let byWidth = scrollViews(in: host).sorted { $0.frame.width > $1.frame.width }
                return (byWidth.first?.frame.height ?? 0, byWidth.dropFirst().map { $0.frame.height })
            }
            try await waitUntil {
                let others = heights().others
                return others.count == 2 && others.allSatisfy { $0 > 40 }
            }
            let shown = heights()
            #expect(shown.others.count == 2 && shown.others.allSatisfy { $0 > 40 && $0 <= 100 })
            #expect(shown.statements >= 80)
        }
    }

    /// Two writes on production run only once the database name is typed.
    @Test func commitRequiresAuthorization() async throws {
        try await SQLiteGridFixture.with(Self.setup, isProduction: true) { fixture in
            let grid = try await fixture.openTable()
            grid.stageDeleteRows([0])
            grid.stageEdit(row: 1, column: 1, text: "changed")
            grid.openReview(session: fixture.session)
            let review = try #require(grid.staging.review)
            #expect(review.expectedName == "shop")
            #expect(review.question != nil)

            #expect(!review.canCommit)
            #expect(review.commit() == nil)
            review.typedName = "Shop"
            #expect(review.commit() == nil)
            #expect(try await fixture.behindTheGrid("SELECT name FROM t") == [[.text("one")], [.text("two")]])

            review.typedName = "shop"
            await review.commit()?.value
            #expect(grid.staging.review == nil)
            #expect(try await fixture.behindTheGrid("SELECT name FROM t") == [[.text("changed")]])
        }
    }

    /// The sheet answers only the question it showed. When the gate asks for
    /// more by then, nothing runs and the new question is shown.
    @Test func commitAnswersOnlyTheQuestionThatWasShown() async {
        let shown = ReviewAnswer(level: .confirm(.deleteBatch(count: 2)), typedName: "")
        let target = WriteTarget(sessionID: UUID(), connectionName: "c", databaseName: "shop", driver: .sqlite)
        let policy = ProtectionPolicy(isProduction: true, softDeletionConfirms: true)
        let batch = WriteRequest.sqlStatements(["DELETE FROM t WHERE id = 1", "DELETE FROM t WHERE id = 2"], target: target)
        #expect(await ProtectionGate.authorize(batch, policy: policy, presenter: shown) == nil)
        let asked = ReviewAnswer(
            level: .typedConfirm(objectName: "shop", reason: .batchOnProduction(count: 2)), typedName: "shop"
        )
        #expect(await ProtectionGate.authorize(batch, policy: policy, presenter: asked) != nil)

        // Without this a warning nobody saw would count as accepted.
        let nothingAsked = ReviewAnswer(level: .safe, typedName: "")
        let delete = WriteRequest.sqlStatements(["DELETE FROM t WHERE id = 1"], target: target)
        let soft = ProtectionPolicy(isProduction: false, softDeletionConfirms: true)
        #expect(await ProtectionGate.authorize(delete, policy: soft, presenter: nothingAsked) == nil)
    }

    @Test func cancelLeavesStagingIntact() async throws {
        try await SQLiteGridFixture.with(Self.setup) { fixture in
            let grid = try await fixture.openTable()
            grid.stageEdit(row: 0, column: 1, text: "changed")
            grid.stageDeleteRows([1])
            grid.pasteRows("3\tadded")
            grid.openReview(session: fixture.session)
            let statements = try #require(grid.staging.review).statements

            // What the sheet does when it is dismissed.
            grid.staging.review = nil

            #expect(grid.pendingCount == 3)
            #expect(grid.displayValue(row: 0, column: 1) == .text("changed"))
            #expect(grid.isRowDeleted(1))
            #expect(try await fixture.behindTheGrid("SELECT name FROM t") == [[.text("one")], [.text("two")]])
            grid.openReview(session: fixture.session)
            #expect(grid.staging.review?.statements == statements)
        }
    }

    /// Every statement the connection got between BEGIN and COMMIT is one the
    /// sheet showed, in the same order, and Copy SQL holds the same text.
    @Test func whatIsShownIsWhatRuns() async throws {
        let detail = TableDetail(
            ref: TableRef(name: "t"),
            columns: [
                ColumnInfo(name: "id", declaredType: "", isNullable: false, defaultValue: nil, isPrimaryKey: true),
                ColumnInfo(name: "name", declaredType: "", isNullable: true, defaultValue: nil, isPrimaryKey: false),
            ],
            indexes: [], foreignKeys: []
        )
        let connection = RecordedConnection(
            matching: .contains,
            replies: [
                .noTransactionIsOpen(.sqlite),
                .rows("SELECT", columns: ["id", "name"], rows: [[.int(1), .text("one")], [.int(2), .text("two")]]),
            ],
            tableDetail: detail
        )
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: .sqlite, name: "shown"),
            connection: connection, capabilities: Capabilities(transactions: true), dialect: TestSQLDialect(),
            driverDisplayName: "Shown", tunnel: nil, recordHistory: false
        )
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let grid = TableTabState(object: SchemaObject(kind: .table, name: "t"))
        grid.load(session: session, catalog: SchemaCatalog(session: session))
        await grid.buffer.waitUntilFinished()
        while !grid.detailLoaded { await Task.yield() }
        grid.stageEdit(row: 0, column: 1, text: "it's; -- \"quoted\"")
        grid.stageDeleteRows([1])
        grid.pasteRows("3\tline\\one")
        grid.openReview(session: session)
        let review = try #require(grid.staging.review)
        let shown = review.statements.map(\.sql)
        #expect(shown.count == 3)
        #expect(review.script == shown.map { $0 + ";" }.joined(separator: "\n"))
        #expect(review.summary?.isEmpty == false)

        await review.commit()?.value

        let writes = ["UPDATE", "DELETE", "INSERT"]
        #expect(connection.statements.filter { sql in writes.contains { sql.hasPrefix($0) } } == shown)
    }

    /// Nothing was saved, so the same statements can be committed again once
    /// the reason is gone, and the sheet stays to say what it was.
    @Test func aRefusedSaveKeepsTheSheetOpen() async throws {
        try await SQLiteGridFixture.with(Self.setup) { fixture in
            let grid = try await fixture.openTable()
            grid.stageEdit(row: 0, column: 1, text: "changed")
            grid.stageEdit(row: 1, column: 1, text: "bad")
            grid.openReview(session: fixture.session)
            let review = try #require(grid.staging.review)

            await review.commit()?.value

            #expect(grid.staging.review === review)
            #expect(review.error?.contains("CHECK") == true)
            #expect(review.canCommit)
            #expect(!grid.isApplying)
            #expect(grid.pendingCount == 2)
            #expect(try await fixture.behindTheGrid("SELECT name FROM t") == [[.text("one")], [.text("two")]])
        }
    }

    /// The same statements would report a table that has changed meanwhile.
    @Test func whatIsPartlyAppliedCannotRunAgain() async throws {
        try await SQLiteGridFixture.with(Self.setup) { fixture in
            for keepsPart in [false, true] {
                let review = ReviewChangesSheetModel(
                    statements: [PlannedStatement(sql: "CREATE TABLE a (id INTEGER)"), PlannedStatement(sql: "CREATE TABLE b (id INTEGER)")],
                    changesSchema: true, session: fixture.session, keepsPart: { keepsPart }
                ) { _ in "refused" }
                #expect(review.canCommit)
                await review.commit()?.value
                #expect(review.error == "refused")
                #expect(review.isPartlyApplied == keepsPart)
                #expect(review.canCommit == !keepsPart)
            }
        }
    }

    @Test func aSecondPressWhileSavingDoesNothing() async throws {
        try await SQLiteGridFixture.with(Self.setup) { fixture in
            let grid = try await fixture.openTable()
            grid.stageEdit(row: 0, column: 1, text: "changed")
            grid.openReview(session: fixture.session)
            let review = try #require(grid.staging.review)
            let first = try #require(review.commit())
            #expect(review.commit() == nil)
            await first.value
            #expect(grid.applyError == nil)
            #expect(grid.pendingCount == 0)
        }
    }

    /// A long value is cut for display only.
    @Test func aLongStatementIsCutOnlyWhereItIsDrawn() {
        let sql = "UPDATE t SET a = '" + String(repeating: "x", count: ReviewedStatementText.longest) + "'"
        let shortened = ReviewedStatementText(sql, showsAll: false)
        #expect(shortened.isShortened)
        #expect(shortened.text.hasSuffix("…"))
        #expect(ReviewedStatementText(sql, showsAll: true).text == sql)
        let short = ReviewedStatementText("DELETE FROM t", showsAll: false)
        #expect(short.text == "DELETE FROM t")
        #expect(!short.isShortened)
        #expect(String(short.highlighted.characters) == "DELETE FROM t")
    }

    @Test(arguments: ["en", "vi"])
    func reviewStringsAreTranslated(language: String) throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Resources/\(language).lproj/Localizable.strings")
        let strings = try #require(NSDictionary(contentsOf: file) as? [String: String])
        for key in [
            "Review Changes", "Review Changes…", "Copy SQL", "Commit", "Cancel", "Statement %lld of %lld",
            "Rows changed: %lld", "Rows added: %lld", "Rows deleted: %lld",
            "Saved rows shown as they were sent, not re-read from the server: %lld.",
            "NULL: %@", "DEFAULT: %@", "Not set: %@", "not set", "Use DEFAULT", "Leave Out",
        ] {
            #expect(strings[key] != nil, "\(key)")
        }
    }

    // MARK: The save shortcut

    @Test func theSaveShortcutFollowsTheActiveTab() async throws {
        try await SQLiteGridFixture.with(Self.setup) { fixture in
            let grid = try await fixture.openTable()
            @MainActor func command() -> SaveCommand { SaveCommand(activeTab: .table(grid), hasSession: true) }
            #expect(command() == .reviewChanges(isEnabled: false))
            grid.stageEdit(row: 0, column: 1, text: "changed")
            #expect(command() == .reviewChanges(isEnabled: true))
            #expect(SaveCommand(activeTab: .table(grid), hasSession: false) == .reviewChanges(isEnabled: false))
            grid.openReview(session: fixture.session)
            #expect(command() == .reviewChanges(isEnabled: false))

            let document = EditorDocument(title: "Query", text: "SELECT * FROM t")
            #expect(SaveCommand(activeTab: .editor(document), hasSession: true) == .saveSQL(isEnabled: true))
            #expect(SaveCommand(activeTab: .tool(.newTable), hasSession: true) == .saveSQL(isEnabled: false))
            #expect(SaveCommand(activeTab: nil, hasSession: true) == .saveSQL(isEnabled: false))

            let details = ObjectTabState(
                SchemaObject(kind: .table, name: "t"), at: .overview, driver: .sqlite, database: "shop",
                reader: ObjectReader(
                    session: fixture.session, catalog: SchemaCatalog(session: fixture.session), connections: ObjectConnections(readLimit: .seconds(600)),
                    isTransactionOpen: { false }
                )
            )
            #expect(SaveCommand(activeTab: .object(details), hasSession: true) == .saveDefinition(isEnabled: false))
            details.show(.definition)
            await details.waitUntilRead()
            #expect(SaveCommand(activeTab: .object(details), hasSession: true) == .saveDefinition(isEnabled: true))
        }
    }
}
