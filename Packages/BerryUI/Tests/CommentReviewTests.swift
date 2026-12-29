import BerryDriverKit
import BerryDriverPostgres
import BerryDriverTestKit
import BerryStore
import Foundation
import Testing

@testable import BerryCore
@testable import BerryGraph
@testable import BerryUI

/// A workspace whose PostgreSQL answers from a script: the table `orders` with
/// its column `note`, and `lines`. A name of `orders` was confirmed beside the
/// comment "Old".
@MainActor
struct CommentedOrders {
    static let orders = CommentEdit(object: TableRef(database: "public", name: "orders"), kind: .table, old: "Old", new: "New")
    static let note = CommentEdit(object: orders.object, kind: .table, column: "note", new: "What the buyer wrote")
    static let lines = CommentEdit(object: TableRef(database: "public", name: "lines"), kind: .table, new: "One row for each item")

    let workspace: WorkspaceViewModel
    let connection: RecordedConnection
    let names: SchemaAnnotations

    /// What the server says of one place. A `comment` of nil is none at all.
    struct Fact {
        var isThere = true
        var mayComment = true
        var comment: String?
    }

    /// - Parameters:
    ///   - facts: for the edits in their order.
    ///   - replies: come before the usual ones.
    ///   - hold: awaited with each statement and the id of the session.
    static func with(
        _ facts: [Fact], isReadOnly: Bool = false, replies: [RecordedConnection.Reply] = [],
        hold: (@Sendable (String, UUID) async -> Void)? = nil, _ body: (CommentedOrders) async throws -> Void
    ) async throws {
        let id = UUID()
        var held: (@Sendable (String) async -> Void)?
        if let hold { held = { sql in await hold(sql, id) } }
        func flag(_ value: Bool) -> BerryValue { .int(value ? 1 : 0) }
        let rows = facts.enumerated().map { place, fact -> [BerryValue] in
            [
                .int(Int64(place)), .text("t"), flag(fact.isThere), flag(fact.mayComment), .int(0), .int(1), flag(fact.comment != nil),
                fact.comment.map(BerryValue.text) ?? .null,
            ]
        }
        let columns = ["place", "kind", "is_there", "may_comment", "in_memory", "is_text", "has_comment", "comment"]
        let connection = RecordedConnection(matching: .contains, replies: replies + [
            .noTransactionIsOpen(PostgresDialect().transactions), .rows("AS may_comment", columns: columns, rows: rows),
        ] + RecordedConnection.Reply.lockWaits, hold: held)
        let session = Session(
            id: id, profileID: nil, protection: ConnectionProtection(isReadOnly: isReadOnly),
            config: ConnectionConfig(driver: .postgres, name: "scripted"), connection: connection,
            capabilities: Capabilities(transactions: true), dialect: PostgresDialect(), driverDisplayName: "Scripted", tunnel: nil,
            recordHistory: false
        )
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        try await UnsavedWorkFixture.with { fixture in
            try await fixture.connect(try await fixture.profile("shop"))
            let workspace = fixture.workspace, own = workspace.session
            // The names are those of the saved connection.
            workspace.session = session
            defer { workspace.session = own }
            let names = try #require(try await workspace.annotations())
            let edit = SchemaAnnotations.Edit(place: orders.place, field: .displayName, value: "Purchases", former: nil)
            let seen = AnnotationFacts(comment: AnnotationFacts.mark(ofComment: "Old"))
            #expect(try names.confirm([edit], by: "An", seen: [orders.place: seen], at: ObjectSamples.day).isEmpty)
            try await body(CommentedOrders(workspace: workspace, connection: connection, names: names))
        }
    }

    /// Whether the name counts as confirmed beside `comment`.
    func isConfirmed(beside comment: String) throws -> Bool {
        try names.all().first?.seen?.comment == AnnotationFacts.mark(ofComment: comment)
    }

    /// The field for the comment of `orders`, opened when that was `comment`.
    func openField(on comment: String, onSaved: @escaping @MainActor (Bool) -> Void = { _ in }) async -> CommentDraft {
        let workspace = workspace
        let draft = CommentDraft(place: "public.orders", work: .init(
            read: { .text(comment) },
            review: { field in
                let edit = CommentEdit(object: Self.orders.object, kind: .table, old: field.former, new: field.wanted)
                try await workspace.reviewComment(edit, from: field, onSaved: onSaved)
            }
        ))
        workspace.annotationSheet = .comment(draft)
        await draft.load()
        return draft
    }

    /// As a run does that saved `texts` as the comment of `orders`, one after
    /// another, in the transaction that is open.
    func follow(_ texts: String...) async throws {
        let session = try #require(workspace.session)
        for text in texts {
            let edit = CommentEdit(object: Self.orders.object, kind: .table, new: text)
            await workspace.follow([edit], on: session, workspace.annotationTarget(in: nil), canBeRolledBack: true)
        }
    }

    func isShown(_ draft: CommentDraft) -> Bool {
        if case .comment(let open)? = workspace.annotationSheet { open === draft } else { false }
    }

    func review(_ edits: [CommentEdit], onApplied: @escaping @MainActor ([CommentEdit]) -> Void = { _ in }) async throws -> ReviewChangesSheetModel {
        try await workspace.reviewComments(edits, onApplied: onApplied)
        guard case .reviewing(let model)? = workspace.annotationSheet else { throw DriverError.unsupported("no review opened") }
        return model
    }
}

/// `DriverRegistry` is shared, so these run one after another.
@MainActor
@Suite("Comments of the database on the screen", .serialized)
struct CommentReviewTests {
    @Test func theReviewShowsWhatGoesAndWhatIsLeftOut() async throws {
        try await CommentedOrders.with([.init(comment: "Old\ntext"), .init(), .init(mayComment: false)]) { shop in
            let orders = CommentEdit(object: CommentedOrders.orders.object, kind: .table, old: "Old\ntext", new: "New")
            let review = try await shop.review([orders, CommentedOrders.note, CommentedOrders.lines])
            #expect(review.statements.map(\.sql) == [
                #"COMMENT ON TABLE "public"."orders" IS 'New'"#,
                #"COMMENT ON COLUMN "public"."orders"."note" IS 'What the buyer wrote'"#,
            ])
            #expect(review.notes == [0: "Replaces “Old text”"])
            #expect(review.warnings == [
                "Not included: public.lines. Your login lacks the rights of the owner, which PostgreSQL asks for.",
            ])
            #expect(review.canCommit && !shop.connection.statements.contains { $0.hasPrefix("COMMENT") })
        }
    }

    @Test func writingACommentDoesNotMakeAConfirmationOld() async throws {
        try await CommentedOrders.with([.init(comment: "Old"), .init()]) { shop in
            var saved: [CommentEdit] = []
            let revision = shop.workspace.annotationsRevision
            let review = try await shop.review([CommentedOrders.orders, CommentedOrders.note]) { saved += $0 }
            #expect(try shop.isConfirmed(beside: "Old"))
            await review.commit()?.value
            #expect(review.error == nil && shop.workspace.annotationSheet == nil)
            #expect(saved.map(\.place) == [CommentedOrders.orders.place, CommentedOrders.note.place])
            #expect(try shop.isConfirmed(beside: "New"))
            #expect(shop.workspace.annotationsRevision > revision)
        }
    }

    @Test func withoutAStatementTheReasonIsSaid() async throws {
        try await CommentedOrders.with([.init(comment: "New")]) { shop in
            let error = await #expect(throws: CommentsNotReviewed.self) { try await shop.review([CommentedOrders.orders]) }
            #expect(error?.localizedDescription == "There is nothing to change: the database has this comment already.")
            #expect(shop.workspace.annotationSheet == nil)
        }
        try await CommentedOrders.with([.init(mayComment: false), .init(isThere: false)]) { shop in
            let one = await #expect(throws: CommentsNotReviewed.self) { try await shop.review([CommentedOrders.orders]) }
            #expect(one?.localizedDescription == "Your login lacks the rights of the owner, which PostgreSQL asks for.")
            let two = await #expect(throws: CommentsNotReviewed.self) {
                try await shop.review([CommentedOrders.orders, CommentedOrders.lines])
            }
            #expect(two?.localizedDescription.contains("public.lines. It was not found in the database.") == true)
        }
    }

    /// Nothing opens, not even for the others, until somebody has seen them.
    @Test func commentsThatNobodyHasSeenAreGivenBack() async throws {
        try await CommentedOrders.with([.init(comment: "Old"), .init(comment: "Written by a colleague"), .init(comment: "Never read")]) { shop in
            let error = await #expect(throws: CommentsChangedMeanwhile.self) {
                try await shop.review([CommentedOrders.orders, CommentedOrders.note, CommentedOrders.lines])
            }
            let changed = try #require(error?.edits)
            #expect(changed.map(\.old) == ["Written by a colleague", "Never read"])
            #expect(changed.map(\.new) == [CommentedOrders.note.new, CommentedOrders.lines.new])
            #expect(shop.workspace.annotationSheet == nil)

            let review = try await shop.review([CommentedOrders.orders] + changed)
            #expect(review.statements.count == 3 && review.notes[1] == "Replaces “Written by a colleague”")
        }
    }

    @Test func aLongCommentThatGoesIsCalledLong() async throws {
        let old = String(repeating: "word ", count: 120) + "end", wanted = CommentedOrders.orders
        try await CommentedOrders.with([.init(comment: old)]) { shop in
            let review = try await shop.review([CommentEdit(object: wanted.object, kind: .table, old: old, new: "New")])
            #expect(review.notes[0]?.hasPrefix("Replaces a comment of 603 characters. It begins with “word word ") == true)
        }
    }

    @Test func aReadOnlyConnectionIsNotAsked() async throws {
        try await CommentedOrders.with([.init()], isReadOnly: true) { shop in
            let error = await #expect(throws: CommentsNotReviewed.self) { try await shop.review([CommentedOrders.orders]) }
            #expect(error?.localizedDescription == ReadOnlyText.reason)
            #expect(shop.connection.statements.isEmpty)
        }
    }

    // MARK: The field

    @Test func theReviewOpensOverTheField() async throws {
        try await CommentedOrders.with([.init(comment: "Old")]) { shop in
            let workspace = shop.workspace, draft = await shop.openField(on: "Old")
            #expect(draft.text == "Old" && draft.phase == .ready)
            draft.startReview()
            await draft.planning?.value
            #expect(draft.problem != nil && draft.review == nil)

            draft.text = " \n"
            #expect(draft.problem == nil)
            draft.startReview()
            await draft.planning?.value
            let review = try #require(draft.review)
            #expect(review.statements.map(\.sql) == [#"COMMENT ON TABLE "public"."orders" IS NULL"#])
            #expect(review.notes == [0: "Removes “Old”"])
            await review.commit()?.value
            #expect(review.error == nil && workspace.annotationSheet == nil)
            #expect(try shop.isConfirmed(beside: ""))
        }
    }

    /// The review shows only the start of the comment that goes, and what was
    /// added stands at its end.
    @Test(arguments: [true, false])
    func aCommentChangedMeanwhileIsShownWholeBeforeTheReview(keepsText: Bool) async throws {
        let old = String(repeating: "word ", count: 120), now = old + "Added by a colleague."
        try await CommentedOrders.with([.init(comment: now)]) { shop in
            let draft = await shop.openField(on: old)
            draft.text = "Mine"
            draft.startReview()
            await draft.planning?.value
            #expect(draft.newer == now && draft.text == "Mine")
            #expect(draft.review == nil && draft.problem == nil && draft.phase == .ready)
            // Nothing goes on before the choice.
            draft.startReview()
            #expect(draft.phase == .ready)

            if keepsText { draft.keepText() } else { draft.useNewer() }
            #expect(draft.newer == nil && draft.former == now && draft.text == (keepsText ? "Mine" : now))
            draft.startReview()
            await draft.planning?.value
            #expect(draft.newer == nil)
            if keepsText {
                #expect(draft.review?.statements.map(\.sql) == [#"COMMENT ON TABLE "public"."orders" IS 'Mine'"#])
            } else {
                #expect(draft.review == nil && draft.problem == "There is nothing to change: the database has this comment already.")
            }
        }
    }

    /// Also when nothing was typed: the text would bring the comment back.
    @Test func aCommentRemovedMeanwhileIsNotBroughtBackUnseen() async throws {
        try await CommentedOrders.with([.init()]) { shop in
            let draft = await shop.openField(on: "Old")
            draft.startReview()
            await draft.planning?.value
            #expect(draft.newer == "" && draft.review == nil)
            #expect(CommentText.changed(to: "") != CommentText.changed(to: "New"))
            draft.useNewer()
            #expect(draft.text.isEmpty && draft.newer == nil)
        }
    }

    // MARK: Two windows

    @Test func anOpenFieldKeepsItsTextWhenAnotherWindowAsks() async throws {
        try await CommentedOrders.with([.init(comment: "Old")]) { shop in
            #expect(shop.workspace.annotationCommands != nil)
            let draft = await shop.openField(on: "Old")
            #expect(shop.workspace.annotationCommands == nil)
            draft.text = "Typed"
            let error = await #expect(throws: CommentsNotReviewed.self) {
                try await shop.workspace.reviewComments([CommentedOrders.orders]) { _ in }
            }
            #expect(error?.localizedDescription == CommentText.otherSheetIsOpen)
            #expect(shop.isShown(draft) && draft.review == nil && draft.text == "Typed")

            let page = await (try NamedOrders()).page()
            shop.workspace.editComment(ofColumn: nil, on: page)
            #expect(shop.isShown(draft) && page.message == CommentText.otherSheetIsOpen)
            shop.workspace.showUnattachedAnnotations()
            #expect(shop.isShown(draft) && shop.workspace.quickActionError == CommentText.otherSheetIsOpen)
        }
    }

    /// It would otherwise be open where nobody sees it, and keep every later
    /// one from opening.
    @Test func theSheetIsShownWhereAWindowIsLeft() throws {
        let workspace = try WorkspaceViewModel(storePath: ":memory:")
        workspace.newEditorTab()
        let tab = workspace.detachTab(try #require(workspace.activeTabID))
        workspace.annotationSheet = .comment(CommentDraft(place: "orders", work: .init(read: { .absent }, review: { _ in })))
        var shown: [String] = []
        workspace.showDetachedTab = { shown.append($0) }
        #expect(workspace.annotationSheetPlace == nil)
        #expect(workspace.bringsAnnotationSheetToFront() && shown.isEmpty)
        workspace.closeWorkspace()
        #expect(workspace.annotationSheetPlace == tab)
        #expect(workspace.bringsAnnotationSheetToFront() && shown == [tab])
        workspace.closeDetachedTab(tab)
        #expect(workspace.annotationSheetPlace == nil)
    }

    /// The review belongs to the field that asked, before it opens and when
    /// it is done.
    @Test func aReviewLeavesTheFieldOfAnotherWindowAlone() async throws {
        try await CommentedOrders.with([.init(comment: "Old")]) { shop in
            let first = await shop.openField(on: "Old")
            first.text = "New"
            let second = await shop.openField(on: "Old")
            first.startReview()
            await first.planning?.value
            #expect(first.review == nil && second.review == nil && shop.isShown(second))

            second.text = "New"
            second.startReview()
            await second.planning?.value
            let review = try #require(second.review)
            let third = await shop.openField(on: "Old")
            await review.commit()?.value
            #expect(review.error == nil && shop.isShown(third))
        }
    }

    // MARK: After the run

    @Test func theCommentThatFailedIsNamed() async throws {
        let refusal = RecordedConnection.Reply.fails("COMMENT ON COLUMN", with: DriverError.queryFailed(message: "disk full", code: nil))
        try await CommentedOrders.with([.init(comment: "Old"), .init()], replies: [refusal]) { shop in
            var saved: [CommentEdit] = []
            let review = try await shop.review([CommentedOrders.orders, CommentedOrders.note]) { saved += $0 }
            await review.commit()?.value
            let error = try #require(review.error)
            #expect(error.contains("Statement 2 of 2 failed") && error.contains("disk full"))
            #expect(error.contains(#"COMMENT ON COLUMN "public"."orders"."note""#))
            #expect(error.contains("The statements before it were rolled back, so nothing was applied."))
            #expect(saved.isEmpty && !review.isPartlyApplied && shop.workspace.annotationSheet != nil)
            #expect(try shop.isConfirmed(beside: "Old"))
        }
    }

    /// The sheet stays open, and the same statements can run again.
    @Test func aLockedTableCanBeTriedAgain() async throws {
        var fields = ServerErrorFields()
        fields.code = "55P03"
        fields.isStop = true
        let locked = DriverError.queryFailed(message: "canceling statement due to lock timeout", code: nil, fields: fields)
        try await CommentedOrders.with([.init(comment: "Old")], replies: [.fails("COMMENT ON", with: locked).once]) { shop in
            var saved: [CommentEdit] = []
            let review = try await shop.review([CommentedOrders.orders]) { saved += $0 }
            await review.commit()?.value
            #expect(review.error == tableLockedMessage && saved.isEmpty)
            #expect(!review.isPartlyApplied && review.canCommit && shop.workspace.annotationSheet != nil)
            await review.commit()?.value
            #expect(review.error == nil && saved == [CommentedOrders.orders] && shop.workspace.annotationSheet == nil)
        }
    }

    /// A ROLLBACK that waited behind the run is done before the names are
    /// told, and then the server has the old comment.
    @Test(arguments: [true, false])
    func namesAskTheServerWhenTheTransactionIsOverAlready(isRolledBack: Bool) async throws {
        try await CommentedOrders.with([.init(comment: isRolledBack ? "Old" : "New")]) { shop in
            let workspace = shop.workspace
            #expect(!workspace.transaction.isActive)
            try await shop.follow("New")
            await workspace.notingChanges?.value
            #expect(workspace.uncommittedChanges.isEmpty)
            #expect(try shop.isConfirmed(beside: isRolledBack ? "Old" : "New"))
        }
    }

    /// The transaction ends before the run returns, as by a ROLLBACK that
    /// waited behind it.
    @Test func aCommentThatCouldBeRolledBackIsNotCalledSaved() async throws {
        try await CommentedOrders.with([.init(comment: "Old")], replies: [.completes("SAVEPOINT berrydb_apply_")], hold: { sql, session in
            guard sql.hasPrefix("COMMENT ON") else { return }
            SessionStateTracker.shared.recordServerTransactionState(.none, sessionID: session)
        }) { shop in
            var isFinal: [Bool] = []
            let workspace = shop.workspace, session = try #require(workspace.session)
            #expect(await workspace.transaction.begin(session: session))
            let draft = await shop.openField(on: "Old") { isFinal.append($0) }
            draft.text = "New"
            draft.startReview()
            await draft.planning?.value
            let review = try #require(draft.review)
            await review.commit()?.value
            #expect(review.error == nil && isFinal == [false])
            await workspace.notingChanges?.value
            #expect(try shop.isConfirmed(beside: "Old"))
        }
    }

    @Test func onlyTheLastOfTwoCommentsForOnePlaceIsNoted() async throws {
        try await CommentedOrders.with([.init(comment: "Newer")]) { shop in
            let workspace = shop.workspace, session = try #require(workspace.session)
            #expect(await workspace.transaction.begin(session: session))
            try await shop.follow("New", "Newer")
            #expect(try workspace.uncommittedChanges.count == 2 && shop.isConfirmed(beside: "Old"))
            #expect(await workspace.transaction.commit(session: session))
            try await GridWindow.untilShown { workspace.uncommittedChanges.isEmpty }
            await workspace.notingChanges?.value
            #expect(try shop.isConfirmed(beside: "Newer"))
        }
    }

    /// PostgreSQL answers COMMIT so when a statement failed before it.
    @Test func aCommitThatTheServerRolledBackNotesNothing() async throws {
        let refusal = RecordedConnection.Reply.fails("COMMIT", with: DriverError.commitRolledBack)
        try await CommentedOrders.with([.init(comment: "Old")], replies: [refusal]) { shop in
            let workspace = shop.workspace, session = try #require(workspace.session)
            #expect(await workspace.transaction.begin(session: session))
            try await shop.follow("New")
            let isCommitted = await workspace.transaction.commit(session: session)
            #expect(!isCommitted)
            try await GridWindow.untilShown { workspace.uncommittedChanges.isEmpty }
            await workspace.notingChanges?.value
            #expect(shop.connection.statements.contains { $0.contains("AS may_comment") })
            #expect(try shop.isConfirmed(beside: "Old"))
        }
    }

    /// As when the connection was lost with the COMMIT, and is back later.
    @Test func aCommentIsAskedForAgainWhenTheServerGaveNoAnswer() async throws {
        let lost = RecordedConnection.Reply.fails("AS may_comment", with: DriverError.notConnected).once
        try await CommentedOrders.with([.init(comment: "New")], replies: [lost]) { shop in
            let workspace = shop.workspace
            try await shop.follow("New")
            await workspace.notingChanges?.value
            #expect(try workspace.uncommittedChanges.count == 1 && shop.isConfirmed(beside: "Old"))
            workspace.noteCommittedChanges()
            await workspace.notingChanges?.value
            #expect(try workspace.uncommittedChanges.isEmpty && shop.isConfirmed(beside: "New"))
        }
    }

    /// Closing it rolls back, and a connection that is gone is not asked.
    @Test func commentsOfAClosedSessionAreForgotten() async throws {
        try await CommentedOrders.with([.init(comment: "New")]) { shop in
            let workspace = shop.workspace, session = try #require(workspace.session)
            #expect(await workspace.transaction.begin(session: session))
            try await shop.follow("New")
            #expect(workspace.uncommittedChanges.count == 1)
            workspace.disconnect()
            workspace.noteCommittedChanges()
            #expect(workspace.uncommittedChanges.isEmpty && workspace.notingChanges == nil)
            let connection = shop.connection
            try await until { connection.statements.contains("ROLLBACK") }
            #expect(!connection.statements.contains { $0.contains("AS may_comment") })
            #expect(try shop.isConfirmed(beside: "Old"))
        }
    }

    @Test func aCommentThatWasNotReadIsNotReplaced() async throws {
        let unread: @MainActor @Sendable () async throws -> ObjectTabState.CommentReading = { .notRead }
        let refused: @MainActor @Sendable () async throws -> ObjectTabState.CommentReading = {
            throw DriverError.queryFailed(message: "permission denied", code: nil)
        }
        for (read, reason) in [(unread, CommentText.reason(.notRead)), (refused, "permission denied")] {
            let draft = CommentDraft(place: "orders", work: .init(read: read, review: { _ in Issue.record("reviewed") }))
            await draft.load()
            guard case .failed(let text) = draft.phase else {
                Issue.record("the field opened")
                continue
            }
            #expect(text.contains(reason))
            draft.startReview()
            #expect(draft.planning == nil)
        }
    }

    @Test func aCommentThatWasNotReadIsAskedForAgain() async {
        final class Answers { var readings: [ObjectTabState.CommentReading] = [.notRead, .notRead, .text("Old")] }
        let answers = Answers()
        let draft = CommentDraft(place: "orders", work: .init(read: { answers.readings.removeFirst() }, review: { _ in }))
        await draft.load()
        for isRead in [false, true] {
            draft.readAgain()
            #expect(draft.phase == .reading)
            await draft.reading?.value
            #expect((draft.phase == .ready) == isRead && draft.text == (isRead ? "Old" : ""))
        }
        // Not over a text that is there.
        draft.text = "Typed"
        draft.readAgain()
        #expect(draft.phase == .ready && draft.text == "Typed")
    }

    @Test func theCommentOfATableIsTakenFromItsRules() {
        var rules = TableRules()
        #expect(ObjectTabState.comment(in: nil) == .notRead && ObjectTabState.comment(in: rules) == .notRead)
        rules.comment = ""
        #expect(ObjectTabState.comment(in: rules) == .absent)
        rules.comment = "Orders"
        #expect(ObjectTabState.comment(in: rules) == .text("Orders"))
        rules.unknown = ["comment"]
        #expect(ObjectTabState.comment(in: rules) == .notRead)
    }

    @Test func aLongTextIsCutOnOneLine() {
        #expect(linesJoined("a\nb\r\n\nc") == "a b c")
        #expect(linesJoined("four", limit: 4) == "four" && linesJoined("three", limit: 4) == "thre…")
        #expect(AnnotationScreenText.setAside(String(repeating: "a", count: 81)).contains(String(repeating: "a", count: 80) + "…"))
    }

    @Test func theButtonStandsOnlyWhereACommentCanBe() {
        let table = ObjectSamples.object(), view = ObjectSamples.object("open_orders", .view)
        for driver in [DriverID.postgres, .sqlserver] {
            #expect(ObjectText.takesComment(table, column: nil, on: driver) && ObjectText.takesComment(view, column: "id", on: driver))
        }
        #expect(ObjectText.takesComment(table, column: "id", on: .mysql) && !ObjectText.takesComment(view, column: nil, on: .mysql))
        #expect(!ObjectText.takesComment(table, column: nil, on: .sqlite) && !ObjectText.takesComment(table, column: "", on: .postgres))
        #expect(!ObjectText.takesComment(ObjectSamples.object("total()", .function), column: nil, on: .postgres))
    }

    // MARK: Words

    @Test func everyObstacleHasItsOwnSentence() {
        let obstacles: [CommentObstacle] = [
            .notOnThisServer, .notForViews, .tooLong(limit: 1_024, isBytes: false), .tooLong(limit: 7_500, isBytes: true),
            .characterNotSupported, .cutOff, .memoryOptimized, .notFound, .notRead, .column(.columnUnreadable), .notOwner,
            .missingPrivilege("ALTER ON [dbo].[orders]"),
        ]
        let texts = obstacles.map { CommentText.reason($0, column: "status") }
        #expect(Set(texts).count == obstacles.count && texts.allSatisfy { $0.hasSuffix(".") })
        #expect(texts[9].contains("status"))
    }

    @Test func missingRightIsNamed() {
        #expect(CommentText.reason(.missingPrivilege("ALTER ON [dbo].[orders]")) == "Your login lacks ALTER ON [dbo].[orders].")
        #expect(CommentText.reason(.notOwner).hasPrefix("Your login lacks "))
        let outcome = CommentPlan.Outcome(saved: [], unknown: [], missingRight: .missingPrivilege("ALTER ON `shop`.`orders`"))
        let text = CommentText.failure(DriverError.queryFailed(message: "command denied", code: 1142), outcome)
        #expect(text.hasPrefix("Your login lacks ALTER ON `shop`.`orders`.\n") && text.contains("command denied"))
    }

    /// What the server advises cannot be done in the review.
    @Test func aNeededCopyIsToldInOwnWords() {
        let advice = "ALGORITHM=INPLACE is not supported for this operation. Try ALGORITHM=COPY."
        let failed = StatementFailure(index: 1, line: nil, error: DriverError.queryFailed(message: advice, code: 1845))
        func undone(of total: Int) -> UndoneApplyError {
            UndoneApplyError(failedStatement: "ALTER TABLE b", failedAt: failed, total: total, failedMayBeApplied: false)
        }
        let partial = PartialApplyError(
            applied: ["ALTER TABLE a"], failedStatement: "ALTER TABLE b", notRun: [], total: 2, failedAt: failed, failedMayBeApplied: false
        )
        let outcome = CommentPlan.Outcome(saved: [], unknown: [], missingRight: nil, needsCopy: true)

        #expect(CommentText.failure(undone(of: 1), outcome) == CommentText.needsCopy)
        for error in [undone(of: 2), partial] as [any Error] {
            let text = CommentText.failure(error, outcome)
            #expect(text.contains(CommentText.needsCopy) && text.contains("ALTER TABLE b") && !text.contains(advice))
        }
        let other = CommentPlan.Outcome(saved: [], unknown: [], missingRight: nil)
        #expect(CommentText.failure(undone(of: 1), other).contains(advice))
    }

    @Test func aPartNamesWhatWasSavedAndWhatIsUnknown() {
        #expect(CommentText.partial(.init(saved: [], unknown: [], missingRight: nil)) == nil)
        let both = CommentText.partial(.init(saved: [CommentedOrders.orders], unknown: [CommentedOrders.note], missingRight: nil))
        let lines = both?.components(separatedBy: "\n")
        #expect(lines?.count == 3 && lines?[0] == "Comments saved: 1 (public.orders)")
        #expect(lines?[1] == "Not known whether they were saved: 1 (public.orders · note)")
    }

    @Test func thePageTellsTheCommentFromTheDescription() {
        #expect(CommentText.onPage(nil, description: "Orders") == "No comment in the database")
        #expect(CommentText.onPage("Orders", description: nil) == "Comment in the database: Orders")
        #expect(CommentText.onPage("1 = open\n2 = paid", description: nil) == "Comment in the database:\n1 = open\n2 = paid")
        #expect(CommentText.edit(isAbsent: true) == "Add Comment…" && CommentText.edit(isAbsent: false) == "Edit Comment…")
        #expect(CommentText.onPage("Orders", description: "Orders") == "The comment in the database says the same.")
        #expect(CommentText.notRead("permission denied") == "Comment in the database not read: permission denied")
    }
}
