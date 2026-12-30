import AppKit
import BerryDriverKit
import BerryDriverTestKit
import Foundation
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryUI

/// What the tab of an object reads and when, against a server that answers
/// from memory.
@MainActor
@Suite("Object tab")
struct ObjectTabStateTests {
    private func makeState(
        of object: SchemaObject = ObjectSamples.object(), at section: ObjectTabState.Section = .overview, driver: DriverID = .postgres,
        _ server: ObjectServer, pasteboard: NSPasteboard = .withUniqueName()
    ) -> ObjectTabState {
        ObjectTabState(
            object, at: section, driver: driver, database: "shop", reader: server.reader,
            isTransactionOpen: { server.isTransactionOpen }, pasteboard: pasteboard, now: { ObjectSamples.day }
        )
    }

    @MainActor
    private final class Box<Value> {
        var value: Value

        init(_ value: Value) { self.value = value }
    }

    private func wait(_ location: SourceLocation = #_sourceLocation, until isTrue: () -> Bool) async throws {
        let deadline = ContinuousClock.now + hangLimit
        while !isTrue(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        try #require(isTrue(), sourceLocation: location)
    }

    // MARK: Reading

    @Test func theOverviewReadsColumnsThenKeysThenNumbersThenComments() async throws {
        let server = ObjectServer(), state = makeState(server)
        #expect(server.asked.isEmpty)
        state.show(.overview)
        #expect(state.isReading)
        #expect(!state.hasContent)
        await state.waitUntilRead()

        #expect(server.asked == [.detail, .keys, .stats, .rules])
        #expect(!state.isReading)
        #expect(state.detail.value?.columns.count == 5)
        #expect(state.stats.value?.estimatedRowCount == 1_284_000)
        #expect(state.readAt == ObjectSamples.day)
        #expect(!state.wantsFocus)
    }

    /// It would push the columns down if it came after them.
    @Test func theHistoryComesWithTheColumns() async throws {
        let server = ObjectServer(), state = makeState(server)
        server.change { $0.history = .production }
        server.ignore([.detail])
        state.show(.overview)
        try await wait { server.isHolding }
        #expect(state.history == nil)
        server.answer()
        server.ignore([.keys])
        try await wait { state.detail.value != nil }
        #expect(state.history == .production)
        server.answer()
        await state.waitUntilRead()

        server.change { $0.history = ObjectSamples.history(until: ObjectSamples.day) }
        state.read()
        await state.waitUntilRead()
        #expect(state.history == ObjectSamples.history(until: ObjectSamples.day))
        #expect(server.asked == [.detail, .keys, .stats, .rules, .detail, .keys, .stats, .rules])
    }

    @Test func theHistoryStaysWhenTheColumnsAreNotReadAgain() async throws {
        let server = ObjectServer(), state = makeState(server)
        server.change { $0.history = .production }
        state.show(.overview)
        await state.waitUntilRead()

        server.change { $0.history = .unreadable }
        server.fail(.detail, with: DriverError.queryFailed(message: "permission denied", code: nil))
        state.read()
        await state.waitUntilRead()
        #expect(state.history == .production && state.failure != nil)

        server.fail(.detail, with: nil)
        server.ignore([.detail])
        state.read()
        let reading = Task { await state.waitUntilRead() }
        try await wait { server.isHolding }
        state.close()
        server.answer()
        await reading.value
        #expect(state.history == .production)
    }

    // MARK: The column it was opened for

    @Test func thePageGoesToTheColumnOnceItIsThere() async throws {
        let server = ObjectServer(), state = makeState(server)
        server.ignore([.detail])
        state.seek(column: "status")
        state.show(.overview)
        try await wait { server.isHolding }
        #expect(state.soughtColumn == "status" && state.columnGoal == nil)
        server.answer()
        server.ignore([.rules])
        try await wait { server.isHolding }
        // The comments can still push it down.
        #expect(state.columnGoal == ObjectTabState.ColumnGoal(place: 2, isSettled: false))
        server.answer()
        await state.waitUntilRead()
        #expect(state.columnGoal == ObjectTabState.ColumnGoal(place: 2, isSettled: true))

        // It is gone to once, and stays marked.
        state.endSeeking()
        #expect(state.columnGoal == nil && state.soughtColumn == "status")
        state.read()
        await state.waitUntilRead()
        #expect(state.columnGoal == nil && state.soughtColumn == "status")

        state.seek(column: "status")
        #expect(state.columnGoal != nil)
        state.seek(column: nil)
        #expect(state.columnGoal == nil && state.soughtColumn == nil)
    }

    /// The columns on an open page can be older than the click.
    @Test func aColumnThatIsNewSinceThePageWasReadIsFound() async throws {
        let server = ObjectServer(), state = makeState(server)
        state.show(.overview)
        await state.waitUntilRead()
        server.change { $0.detail = ObjectSamples.detail("orders", [ObjectSamples.column("id", "bigint"), ObjectSamples.column("note", "text")]) }
        state.seek(column: "note")
        state.show(.overview)
        #expect(state.columnGoal == nil && state.soughtColumn == "note")
        await state.waitUntilRead()
        #expect(state.columnGoal == ObjectTabState.ColumnGoal(place: 1, isSettled: true))
    }

    @Test func aColumnThatIsGoneIsPassedOver() async throws {
        let server = ObjectServer(), state = makeState(server)
        state.seek(column: "colour")
        state.show(.overview)
        await state.waitUntilRead()
        #expect(state.soughtColumn == nil && state.columnGoal == nil)
        #expect(state.message == nil && state.failure == nil)
    }

    /// Trying again is still about the same column.
    @Test func aFailedReadingKeepsTheColumn() async throws {
        let server = ObjectServer(), state = makeState(server)
        server.fail(.detail, with: DriverError.queryFailed(message: "permission denied", code: nil))
        state.seek(column: "total")
        state.show(.overview)
        await state.waitUntilRead()
        #expect(state.failure != nil && state.columnGoal == nil)
        server.fail(.detail, with: nil)
        state.read()
        await state.waitUntilRead()
        #expect(state.columnGoal == ObjectTabState.ColumnGoal(place: 3, isSettled: true))
    }

    /// 300 columns, of which the first have a comment.
    private func fill(_ server: ObjectServer, commented: Int = 300, comment: String = "What it is for.") {
        let names = (0..<300).map { "column_\($0)" }
        server.change {
            $0.detail = ObjectSamples.detail("orders", names.map { ObjectSamples.column($0, "text") })
            var rules = $0.rules ?? TableRules()
            rules.columns = names.prefix(commented).map { name in
                var column = TableRules.Column(name: name)
                column.comment = comment
                return column
            }
            $0.rules = rules
        }
    }

    /// It fills the window, so the window is the pane.
    private func page(_ state: ObjectTabState, _ scroller: PageScroller) -> some View {
        ObjectOverviewView(state: state, detail: state.detail.value, isUsable: true, scroller: scroller, onAction: { _ in }) { EmptyView() }
    }

    /// Where the row with the mark is drawn, in points from the top of the
    /// pane: what changes left of the texts when the mark goes from a page at
    /// rest. Nil when that is nothing.
    private func markedRow(of state: ObjectTabState, in view: NSView) async throws -> ClosedRange<CGFloat>? {
        func edge() throws -> [NSColor?] {
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let x = Int((ObjectListWidths.margin - 3) * CGFloat(bitmap.pixelsWide) / view.bounds.width)
            return (0..<bitmap.pixelsHigh).map { bitmap.colorAt(x: x, y: $0) }
        }
        var marked = try edge()
        for _ in 0..<100 {
            try await Task.sleep(for: .milliseconds(20))
            view.layoutSubtreeIfNeeded()
            let next = try edge()
            if next == marked { break }
            marked = next
        }
        state.seek(column: nil)
        var changed: [Int] = []
        for _ in 0..<100 where changed.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
            view.layoutSubtreeIfNeeded()
            let plain = try edge()
            changed = marked.indices.filter { marked[$0] != plain[$0] }
        }
        guard let first = changed.first, let last = changed.last else { return nil }
        let points = view.bounds.height / CGFloat(marked.count)
        return CGFloat(first) * points...CGFloat(last + 1) * points
    }

    /// Far below, in a table that does not fit the pane, and still in sight
    /// after the comments have made all rows higher, or only the first ones,
    /// from which the height of the others is guessed.
    @Test(arguments: [true, false]) func theColumnComesIntoSight(isEven: Bool) async throws {
        let server = ObjectServer(), state = makeState(server), scroller = PageScroller()
        if isEven { fill(server) } else { fill(server, commented: 40, comment: String(repeating: "What it is for, in many words. ", count: 20)) }
        server.ignore([.rules])
        state.seek(column: "column_200")
        state.show(.overview)
        try await wait { server.isHolding }
        @MainActor func expectTheRow(in view: NSView, _ time: String) async throws {
            let row = try await markedRow(of: state, in: view), height = view.bounds.height
            let isWhole = row.map { $0.lowerBound > 0 && $0.upperBound < height } ?? false
            let place = row.map { "\($0.lowerBound) to \($0.upperBound)" } ?? "nowhere"
            #expect(isWhole, "\(time): \(place) in a pane of \(height), after \(scroller.steps) steps, at \(scroller.extent)")
        }
        _ = try await ViewSnapshot.picture(of: page(state, scroller), size: CGSize(width: 900, height: 500)) { view in
            try await ViewSnapshot.wait(for: view) { scroller.steps > 0 && scroller.goal == nil }
            #expect(state.columnGoal?.isSettled == false)
            try await expectTheRow(in: view, "before the comments")

            let steps = scroller.steps
            state.seek(column: "column_200")
            try await ViewSnapshot.wait(for: view) { scroller.steps > steps && scroller.goal == nil }
            server.answer()
            await state.waitUntilRead()
            // The page says itself when it is there.
            try await ViewSnapshot.wait(for: view) { state.columnGoal == nil }
            #expect(state.soughtColumn == "column_200")
            try await expectTheRow(in: view, "after the comments")
        }
    }

    /// Comments that come later do not take a person back to the column, who
    /// has pressed a key that scrolls or types a name by then.
    @Test(arguments: [true, false]) func aPersonWhoTurnsElsewhereStaysThere(byKey: Bool) async throws {
        let orders = try NamedOrders(), server = orders.server, scroller = PageScroller()
        fill(server)
        let state = await orders.page(), names = try #require(state.names)
        server.ignore([.rules])
        state.seek(column: "column_200")
        state.show(.overview)
        try await wait { server.isHolding }
        _ = try await ViewSnapshot.picture(of: page(state, scroller), size: CGSize(width: 900, height: 500)) { view in
            try await ViewSnapshot.wait(for: view) { scroller.steps > 0 && scroller.goal == nil }
            #expect(state.columnGoal?.isSettled == false)
            let steps = scroller.steps
            if byKey {
                #expect(scroller.scroll(.home) == .handled)
            } else {
                names.edit(AnnotationEditor.Spot(column: "column_3", field: .displayName))
            }
            try await ViewSnapshot.wait(for: view) { state.columnGoal == nil && scroller.goal == nil && (byKey || scroller.steps > steps) }
            server.answer()
            await state.waitUntilRead()
            // Time in which the page could go back.
            for _ in 0..<30 {
                view.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            let scroll = try #require(ViewSnapshot.scrollView(in: view)), content = try #require(scroll.documentView)
            let top = scroll.documentVisibleRect.minY, height = content.frame.height
            #expect(top < height / 10, "\(top) of \(height), after \(scroller.steps) steps")
        }
    }

    /// The panel grows once it is known what the count takes. That can be
    /// seconds after the click.
    @Test(arguments: [true, false]) func aCountLeavesAPersonWhoWentOn(hasMoved: Bool) async throws {
        let server = ObjectServer(), stand = ReadingStand(), scroller = PageScroller()
        fill(server)
        stand.cost = .failure(SideConnectionInUse())
        let state = ObjectTabState(
            ObjectSamples.object(), at: .overview, driver: .postgres, database: "shop", reader: server.reader,
            newRowCount: { stand.model(of: $0.object.ref) }, pasteboard: .withUniqueName(), now: { ObjectSamples.day }
        )
        state.show(.overview)
        await state.waitUntilRead()
        _ = try await ViewSnapshot.picture(of: page(state, scroller), size: CGSize(width: 900, height: 500)) { view in
            state.countRows()
            let count = try #require(state.rowCount)
            // The panel asks as it appears, and has no answer yet.
            try await ViewSnapshot.wait(for: view) { count.problem != nil && scroller.extent.end > 1_000 }
            if hasMoved {
                #expect(scroller.scroll(.end) == .handled)
                try await ViewSnapshot.wait(for: view) { scroller.extent.offset > 1_000 }
            }
            stand.cost = .success(ReadingStand.cost())
            count.load()
            try await ViewSnapshot.wait(for: view) { count.cost != nil && (hasMoved || scroller.steps > 0) }
            // Time in which the page could go back.
            for _ in 0..<30 {
                view.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            let offset = scroller.extent.offset
            #expect((scroller.steps == 0) == hasMoved && (offset > 1_000) == hasMoved, "at \(offset), after \(scroller.steps) steps")
        }
    }

    // MARK: Keys

    @Test func keysAreToldApartByTheirDirection() {
        let own = ObjectSamples.key("orders", ["parent_id"], to: "orders")
        let hidden = ObjectSamples.key("orders", ["owner_id"], to: nil, nil)
        let keys = ObjectKeys(ObjectSamples.orderKeys + [own, hidden], of: TableRef(database: "public", name: "orders", catalog: "shop"))
        #expect(keys.outgoing.flatMap { $0.pairs.map(\.column) } == ["customer_id", "parent_id", "owner_id"])
        #expect(keys.incoming.map(\.source.name) == ["order_items", "refunds", "orders"])
    }

    @Test func aSectionIsReadWhenItIsShownForTheFirstTime() async {
        let server = ObjectServer(), state = makeState(server)
        state.show(.overview)
        await state.waitUntilRead()
        state.section = .definition
        await state.waitUntilRead()
        #expect(server.asked == [.detail, .keys, .stats, .rules, .definition])
        #expect(state.lineCount == 3)

        state.section = .overview
        state.section = .definition
        #expect(!state.isReading)
        #expect(server.asked.count == 5)
    }

    /// The menu asks for what the server says now, also when the tab is open.
    @Test func openingItAgainReadsItAgain() async {
        let server = ObjectServer(), state = makeState(server)
        state.show(.definition)
        await state.waitUntilRead()
        #expect(state.wantsFocus)
        server.change { $0.definition = "CREATE TABLE orders (id bigint);" }
        state.show(.definition)
        #expect(state.definition.value?.contains("integer") == true)
        await state.waitUntilRead()

        #expect(server.asked == [.definition, .definition])
        #expect(state.definition.value == "CREATE TABLE orders (id bigint);")
        #expect(state.lineCount == 1)
    }

    /// Counting the rows of a large SQLite table can take minutes.
    @Test func theDefinitionDoesNotWaitForTheNumbers() async throws {
        let server = ObjectServer(), state = makeState(server)
        server.ignore([.stats])
        state.show(.overview)
        try await wait { server.isHolding }
        #expect(state.hasContent)
        #expect(state.keys.value != nil)

        state.section = .definition
        await state.waitUntilRead()
        #expect(state.definition.value != nil)
        #expect(state.stats.isReading)

        server.answer()
        try await wait { !state.stats.isReading }
        #expect(state.stats.value != nil)
    }

    /// The schema is listed again after each statement that changes it, and
    /// rows are not counted for that.
    @Test func aNewListOfTheSchemaReadsTheStructureAgain() async {
        let server = ObjectServer(), state = makeState(driver: .sqlite, server)
        state.show(.overview)
        await state.waitUntilRead()
        let revision = state.revision

        state.schemaWasListed()
        #expect(state.revision == revision + 1)
        #expect(!state.isReading)
        state.readIfNeeded()
        await state.waitUntilRead()
        #expect(server.asked == [.detail, .keys, .stats, .detail, .keys])
        #expect(state.stats.value != nil)
        state.readIfNeeded()
        #expect(!state.isReading)
    }

    @Test func aClosedTabStopsReading() async throws {
        let server = ObjectServer(), state = makeState(server)
        server.ignore([.detail])
        state.show(.overview)
        try await wait { server.isHolding }
        state.close()
        #expect(!state.isReading)
        server.answer()
        for _ in 0..<20 { await Task.yield() }
        #expect(state.detail.value == nil)
        #expect(server.asked == [.detail])
    }

    // MARK: An open transaction

    /// On PostgreSQL the read of a table that is gone is an error, and one
    /// on the connection of the transaction would undo all of it.
    @Test func aTableThatIsGoneFromTheListIsNotAskedFor() async {
        let server = ObjectServer(), state = makeState(server)
        state.show(.overview)
        await state.waitUntilRead()
        server.change { $0.isTransactionOpen = true }
        let asked = server.asked.count

        state.schemaWasListed(.gone)
        state.readIfNeeded()
        #expect(state.isGone)
        #expect(state.hasContent)
        state.section = .definition
        #expect(!state.isReading)
        #expect(server.asked.count == asked)

        // The rollback brings it back.
        server.change { $0.isTransactionOpen = false }
        state.schemaWasListed(.listed)
        state.readIfNeeded()
        await state.waitUntilRead()
        #expect(!state.isGone)
        #expect(state.definition.value != nil)
    }

    @Test func aChangedTableIsReadWhenTheTransactionHasEnded() async {
        let server = ObjectServer(), state = makeState(server)
        state.show(.overview)
        await state.waitUntilRead()
        server.change { $0.isTransactionOpen = true }
        let asked = server.asked.count, key = state.readingKey

        state.schemaWasListed(.listed)
        #expect(state.readingKey != key)
        state.readIfNeeded()
        #expect(state.waiting == .changed)
        #expect(state.hasContent)
        #expect(!state.isReading)
        #expect(server.asked.count == asked)

        let waitingKey = state.readingKey
        server.change { $0.isTransactionOpen = false }
        #expect(state.readingKey != waitingKey)
        state.readIfNeeded()
        await state.waitUntilRead()
        #expect(state.waiting == nil)
        #expect(server.asked.count > asked)
        #expect(server.askedInTransaction.isEmpty)
    }

    /// Only a click reads on the connection of the transaction. What it
    /// brought is read again when the transaction has ended, since a rollback
    /// takes it back.
    @Test func whatTheTransactionChangedIsReadOnRequest() async {
        let server = ObjectServer(), state = makeState(server)
        state.show(.overview)
        await state.waitUntilRead()
        #expect(state.includesOpenChanges == nil)
        server.change { $0.isTransactionOpen = true }
        #expect(state.includesOpenChanges == false)
        state.schemaWasListed(.listed)

        state.read()
        await state.waitUntilRead()
        #expect(server.askedInTransaction == [.detail, .keys, .stats, .rules])
        #expect(state.waiting == nil)
        #expect(state.includesOpenChanges == true)
        // The definition still waits.
        state.section = .definition
        #expect(state.waiting == .changed)
        #expect(!state.isReading)
        state.section = .overview

        server.change { $0.isTransactionOpen = false }
        state.readIfNeeded()
        #expect(state.isReading)
        await state.waitUntilRead()
        #expect(server.askedInTransaction.count == 4)
    }

    /// The transaction changed the table before the tab was opened, so the
    /// tab shows what was there before. A commit does not list the schema
    /// again.
    @Test(arguments: ObjectTabState.Section.allCases)
    func whatWasReadBesideATransactionIsReadAgainAfterIt(_ section: ObjectTabState.Section) async {
        let server = ObjectServer(), state = makeState(at: section, server)
        server.change { $0.isTransactionOpen = true }
        state.show(section)
        await state.waitUntilRead()
        #expect(state.hasContent)
        #expect(state.includesOpenChanges == false)
        let asked = server.asked
        state.readIfNeeded()
        #expect(!state.isReading)

        server.change { $0.isTransactionOpen = false }
        state.readIfNeeded()
        #expect(state.isReading)
        await state.waitUntilRead()
        #expect(server.asked == asked + asked)
        state.readIfNeeded()
        #expect(!state.isReading)
    }

    /// The answer to a question from before the commit is not shown as what
    /// is there after it.
    @Test func aTransactionThatEndsDuringTheReadingStartsItAgain() async throws {
        let server = ObjectServer(), state = makeState(server)
        server.change { $0.isTransactionOpen = true }
        server.ignore([.detail])
        state.show(.overview)
        try await wait { server.isHolding }

        server.change { $0.isTransactionOpen = false }
        state.readIfNeeded()
        server.answer()
        await state.waitUntilRead()
        #expect(server.asked == [.detail, .detail, .keys, .stats, .rules])
        #expect(state.hasContent)
    }

    /// Asked for again, the dropped table is still there for the other
    /// connection. After the commit it is gone.
    @Test func aDropIsSeenAfterTheCommit() async {
        let server = ObjectServer(), state = makeState(server)
        state.show(.overview)
        await state.waitUntilRead()
        server.change { $0.isTransactionOpen = true }
        state.schemaWasListed(.gone)
        state.read()
        await state.waitUntilRead()
        #expect(!state.isGone)
        #expect(state.includesOpenChanges == false)

        server.change {
            $0.isTransactionOpen = false
            $0.isListed = false
        }
        server.fail(.detail, with: DriverError.queryFailed(message: "does not exist", code: nil))
        state.readIfNeeded()
        await state.waitUntilRead()
        #expect(state.isGone)
    }

    @Test(arguments: ObjectTabState.Section.allCases)
    func withOneConnectionNothingIsReadByItself(_ section: ObjectTabState.Section) async {
        let server = ObjectServer(), state = makeState(at: section, server)
        server.change {
            $0.isTransactionOpen = true
            $0.hasOneConnection = true
        }
        state.show(section)
        await state.waitUntilRead()
        #expect(state.waiting == .noConnection)
        #expect(!state.isReading)
        #expect(!state.hasContent)
        #expect(state.failure == nil)
        #expect(server.asked.isEmpty)

        state.read()
        await state.waitUntilRead()
        #expect(state.hasContent)
        #expect(server.asked == server.askedInTransaction)
    }

    /// The other connection waited for a lock of the transaction until its
    /// time limit. That is said, and not the limit. The answer to Read Now is
    /// shown, also when it is an error.
    @Test(arguments: ObjectTabState.Section.allCases)
    func aFailureBehindATransactionNamesTheTransaction(_ section: ObjectTabState.Section) async {
        let server = ObjectServer(), state = makeState(at: section, server)
        let question: ObjectServer.Question = section == .overview ? .detail : .definition
        server.fail(question, with: DriverError.queryFailed(message: "canceling statement due to statement timeout", code: nil))
        server.change { $0.isTransactionOpen = true }
        state.show(section)
        await state.waitUntilRead()
        guard case .waiting(.unseen)? = state.obstacle else {
            Issue.record("\(String(describing: state.obstacle))")
            return
        }

        server.fail(question, with: DriverError.queryFailed(message: "permission denied", code: nil))
        state.read()
        await state.waitUntilRead()
        #expect(server.askedInTransaction.contains(question))
        guard case .failed(let failure)? = state.obstacle else {
            Issue.record("\(String(describing: state.obstacle))")
            return
        }
        #expect(failure.message == "permission denied")

        server.fail(question, with: nil)
        state.read()
        await state.waitUntilRead()
        #expect(state.obstacle == nil)
    }

    /// Another connection does not see a table that the transaction made.
    @Test func aTableOfTheOpenTransactionIsNotGone() async {
        let server = ObjectServer(), state = makeState(server)
        server.fail(.detail, with: DriverError.queryFailed(message: "does not exist", code: nil))
        server.change {
            $0.isTransactionOpen = true
            $0.isListed = false
        }
        state.show(.overview)
        await state.waitUntilRead()
        #expect(!state.isGone)
        #expect(state.waiting == .unseen)

        server.fail(.detail, with: nil)
        server.change { $0.isTransactionOpen = false }
        state.readIfNeeded()
        await state.waitUntilRead()
        #expect(state.hasContent)
    }

    // MARK: Kinds of objects

    @Test(arguments: [SchemaObjectKind.function, .procedure, .trigger])
    func aRoutineOpensAtItsOverview(_ kind: SchemaObjectKind) async {
        let server = ObjectServer(), state = makeState(of: ObjectSamples.object("refresh", kind), server)
        server.change { $0.routines = [ListedRoutines.closeMonth] }
        #expect(!state.hasRows)
        state.show(.overview)
        await state.waitUntilRead()
        #expect(state.section == .overview)
        #expect(state.hasContent && !state.isReading)
        #expect(state.readAt == ObjectSamples.day)
        #expect(server.asked == [.routine])
        state.show(.definition)
        await state.waitUntilRead()
        #expect(server.asked == [.routine, .definition])
    }

    /// Neither a number nor the way to one.
    @Test func aProcedureHasNoNumberOfRows() async {
        let server = ObjectServer(), state = makeState(of: ObjectSamples.object("close_month", .procedure), driver: .sqlite, server)
        server.change { $0.routines = [ListedRoutines.closeMonth] }
        state.show(.overview)
        await state.waitUntilRead()
        #expect(!state.canCountRows)
        #expect(state.stats.value == nil && state.detail.value == nil)
        #expect(!server.asked.contains(.stats) && server.refusedCounts == 0)
    }

    @Test func aRoutineThatTheServerDoesNotListIsGone() async {
        let server = ObjectServer(), state = makeState(of: ObjectSamples.object("refresh", .function), server)
        server.change { $0.isListed = false }
        state.show(.overview)
        await state.waitUntilRead()
        #expect(state.isGone)

        // It is there, and the server says no more.
        server.change { $0.isListed = true }
        state.read()
        await state.waitUntilRead()
        #expect(!state.isGone && state.routines.value?.isEmpty == true)
    }

    @Test func aRoutineThatCannotBeReadSaysWhy() async {
        let server = ObjectServer(), state = makeState(of: ObjectSamples.object("refresh", .function), server)
        server.fail(.routine, with: DriverError.queryFailed(message: "canceling statement", code: nil))
        state.show(.overview)
        await state.waitUntilRead()
        #expect(state.failure != nil && !state.isGone && !state.hasContent)
        // A statement that took too long, which nobody cancelled.
        server.fail(.routine, with: DriverError.cancelled)
        state.read()
        await state.waitUntilRead()
        #expect(state.failure?.message == "The server did not answer in time.")
    }

    /// A routine is read on the connection of a transaction only when somebody
    /// asks for that.
    @Test func anOpenTransactionIsRespected() async {
        let server = ObjectServer(), state = makeState(of: ObjectSamples.object("close_month", .procedure), server)
        server.change {
            $0.routines = [ListedRoutines.closeMonth]
            $0.isTransactionOpen = true
            $0.hasOneConnection = true
        }
        state.show(.overview)
        await state.waitUntilRead()
        #expect(state.waiting == .noConnection && !state.hasContent && !state.isReading)
        #expect(server.asked.isEmpty)
        state.read()
        await state.waitUntilRead()
        #expect(state.hasContent && state.includesOpenChanges == true)
        #expect(server.askedInTransaction == [.routine])
    }

    /// The page of a table is there before anything stored is looked up.
    @Test func whatIsStoredIsReadApart() async {
        let server = ObjectServer(), state = makeState(server)
        let table = ListedRoutines.table("orders"), use = ListedRoutines.catalog(ListedRoutines.shop).using(table)
        server.change { $0.routinesUsing = .read(TableRoutines(use, on: table)) }
        state.show(.overview)
        await state.waitUntilRead()
        #expect(state.hasContent && state.routinesUsing == nil)
        await state.readStored()
        #expect(state.routinesUsing?.value?.searched == 4)
        #expect(state.recorded == nil)
        #expect(!server.asked.contains(.routine))
    }

    /// Two tables have a trigger of one name, and the list of the server
    /// begins with the other one.
    @Test func theClickedTriggerStandsFirst() async {
        let ids = ["bills", "orders", "customers"].map { ListedRoutines.id("log", .trigger, on: $0) }
        let server = ObjectServer(), state = makeState(of: ObjectSamples.object("log", .trigger, schema: "shop"), server)
        server.change { $0.routines = ids.map { ListedRoutines.info($0) } }
        state.show(.overview)
        await state.waitUntilRead()
        #expect(state.chosen == nil && state.routinesInOrder.map(\.id) == ids)
        state.choose(ids[1])
        #expect(state.routinesInOrder.map(\.id) == [ids[1], ids[0], ids[2]])
        // The sidebar does not say which one is meant.
        state.choose(nil)
        #expect(state.chosen == ids[1])
        state.choose(ids[2])
        #expect(state.routinesInOrder.first?.id == ids[2])
    }

    /// The server and the store answer in either order.
    @Test(arguments: [true, false])
    func aLaterChangeWithTheSameTextIsFound(storeIsFirst: Bool) async {
        let id = ListedRoutines.id("close_month"), text = "CREATE PROCEDURE close_month AS SELECT 1"
        let server = ObjectServer(), state = makeState(of: ObjectSamples.object("close_month", .procedure, schema: "shop"), server)
        var recorded = RecordedRoutine()
        recorded.versions[id] = .init(text: text, since: ListedRoutines.readAt.addingTimeInterval(-60))
        let stored = recorded
        server.change {
            $0.routines = [ListedRoutines.info(id, text: text, changedAt: ListedRoutines.readAt)]
            $0.recorded = .read(stored)
        }
        if storeIsFirst { await state.readStored() }
        #expect(state.unexplainedChanges[id] == nil)
        state.show(.overview)
        await state.waitUntilRead()
        if !storeIsFirst { await state.readStored() }
        #expect(state.unexplainedChanges[id]?.count == 1)
        // The next reading finds another text.
        server.change { $0.routines = [ListedRoutines.info(id, text: text + "0", changedAt: ListedRoutines.readAt)] }
        state.read()
        await state.waitUntilRead()
        #expect(state.unexplainedChanges[id] == [])
    }

    /// SQLite counts the rows, and for a view that means to run it.
    @Test(arguments: [DriverID.sqlite, .libsql, .postgres])
    func aViewIsNotRunToCountItsRows(_ driver: DriverID) async {
        let server = ObjectServer(), state = makeState(of: ObjectSamples.object("daily", .view), driver: driver, server)
        state.show(.overview)
        await state.waitUntilRead()
        let isAsked = driver == .postgres
        let questions: [ObjectServer.Question] = isAsked ? [.detail, .stats, .rules, .sources] : [.detail, .sources]
        #expect(server.asked == questions)
        let rows = ObjectText.facts(of: state.object, on: driver, state.stats, isRead: state.readsStats).first
        let mark: EvidenceMark = isAsked ? .estimated : .notChecked
        #expect(rows?.mark == mark)
    }

    // MARK: Counting

    /// The columns are there, and the rows are not counted.
    @Test(arguments: [ObjectReader.Refusal.countsOnlyWhenAsked, .countTookTooLong])
    func aCountThatHoldsUpOthersIsNotMade(_ refusal: ObjectReader.Refusal) async throws {
        let server = ObjectServer(), state = makeState(driver: .sqlite, server)
        server.change {
            $0.countRefusal = refusal
            $0.stats = ObjectSamples.counted
        }
        state.show(.overview)
        await state.waitUntilRead()
        #expect(server.asked == [.detail, .keys])
        let reason: Evidence.Reason = refusal == .countTookTooLong ? .tookTooLong : .onlyWhenAsked
        #expect(state.uncounted == reason)
        func rows() throws -> ObjectFact {
            let facts = ObjectText.facts(
                of: state.object, on: .sqlite, state.stats, isRead: state.readsStats, uncounted: state.uncounted
            )
            return try #require(facts.first)
        }
        #expect(try rows().value == nil)
        #expect(try rows().mark == .notChecked)
    }

    /// Nothing that reads rows is sent. Of the other engines the catalog gives
    /// an estimate; hosted libSQL can charge for every row that is read, and in
    /// production nobody has asked for the work.
    @Test(arguments: DriverID.allCases.filter { ![.redis, .mongodb, .qdrant, .elasticsearch].contains($0) }, [false, true])
    func openingATableSendsNoCount(_ driver: DriverID, isProduction: Bool) async throws {
        let server = ObjectServer(), counts = Box(0)
        let state = ObjectTabState(
            ObjectSamples.object(), at: .overview, driver: driver, database: "shop", reader: server.reader,
            isProduction: { isProduction },
            newRowCount: { _ in
                counts.value += 1
                return nil
            },
            pasteboard: .withUniqueName(), now: { ObjectSamples.day }
        )
        state.show(.overview)
        await state.waitUntilRead()
        state.read()
        await state.waitUntilRead()
        state.schemaWasListed(.listed)
        state.readIfNeeded()
        await state.waitUntilRead()
        #expect(counts.value == 0)
        #expect(state.rowCount == nil)
        // The only exception is a plain file, whose count ends after a second.
        let isPlainFile = driver == .sqlite && !isProduction
        #expect(server.asked.contains(.stats) == (!ObjectText.countsRows(driver) || isPlainFile))
        if ObjectText.countsRows(driver), !isPlainFile {
            let found = try #require(rows(of: state))
            #expect(found.mark == .notChecked)
            #expect(found.note == "Not counted, because the server would read the whole table")
        }
    }

    /// The open connection can be marked as production at any time.
    @Test func aFileThatBecomesProductionIsNotCountedAgain() async {
        let server = ObjectServer(), isProduction = Box(false)
        let state = ObjectTabState(
            ObjectSamples.object(schema: nil), at: .overview, driver: .sqlite, database: "shop", reader: server.reader,
            isProduction: { isProduction.value }, pasteboard: .withUniqueName(), now: { ObjectSamples.day }
        )
        state.show(.overview)
        await state.waitUntilRead()
        #expect(server.asked.count { $0 == .stats } == 1)
        isProduction.value = true
        state.read()
        await state.waitUntilRead()
        #expect(server.asked.count { $0 == .stats } == 1)
        #expect(state.stats.value != nil)
    }

    /// The schema is listed again after each statement that changes it.
    @Test func aCountThatTookTooLongIsNotBegunAgain() async {
        let server = ObjectServer(), state = makeState(driver: .sqlite, server)
        server.change { $0.countRefusal = .countTookTooLong }
        state.show(.overview)
        await state.waitUntilRead()
        #expect(server.refusedCounts == 1)
        state.schemaWasListed(.listed)
        state.readIfNeeded()
        await state.waitUntilRead()
        #expect(server.refusedCounts == 1)
        #expect(state.uncounted == .tookTooLong)

        // Another connection can be had by now.
        server.change { $0.countRefusal = .countsOnlyWhenAsked }
        state.read()
        await state.waitUntilRead()
        server.change { $0.countRefusal = nil }
        state.schemaWasListed(.listed)
        state.readIfNeeded()
        await state.waitUntilRead()
        #expect(state.stats.value != nil)
    }

    private func rows(of state: ObjectTabState) -> ObjectFact? {
        ObjectText.facts(
            of: state.object, on: state.driver, state.stats, isRead: state.readsStats, uncounted: state.uncounted, passed: state.passedRows
        ).first
    }

    /// Nobody asked for it, and it still says how far it came.
    @Test func aCountThatTookTooLongSaysAtLeast() async throws {
        let server = ObjectServer(), state = makeState(driver: .sqlite, server)
        server.change {
            $0.countRefusal = .countTookTooLong
            $0.passedRows = 58_000_000
        }
        state.show(.overview)
        await state.waitUntilRead()
        try await wait { state.passedRows != nil }
        #expect(rows(of: state)?.value == "At least \(58_000_000.formatted())")
        #expect(rows(of: state)?.note == "Counted up to here, then stopped because it took too long")
    }

    /// The size is read after the count and can take longer.
    @Test(arguments: [Int64(0), 15_000_000])
    func aCountThatDidEndIsWholeWithoutTheSize(_ count: Int64) async throws {
        let server = ObjectServer(), state = makeState(driver: .sqlite, server)
        server.change {
            $0.countRefusal = .countTookTooLong
            $0.passedRows = count
            $0.isCountComplete = true
        }
        state.show(.overview)
        await state.waitUntilRead()
        try await wait { state.passedRows != nil }
        let facts = ObjectText.facts(
            of: state.object, on: .sqlite, state.stats, isRead: true, uncounted: state.uncounted, passed: state.passedRows
        )
        #expect(facts.map(\.value) == [count.formatted(), nil])
        #expect(facts.map(\.mark) == [.measured, .notChecked])
        #expect(facts.map(\.note) == ["Counted", "Not read"])
        let evidence = try #require(facts.first?.evidence)
        #expect(EvidenceText.summary(of: evidence) == "Every row was counted.")
    }

    /// The words of the server say what it refuses, and can be copied from
    /// the panel.
    @Test func aRefusalIsSaidInTheWordsOfTheServer() async throws {
        let server = ObjectServer(), state = makeState(server)
        server.fail(.stats, with: DriverError.queryFailed(message: "permission denied for schema crm", code: nil))
        state.show(.overview)
        await state.waitUntilRead()
        let found = try #require(rows(of: state)), evidence = try #require(found.evidence)
        #expect(found.value == nil)
        #expect(found.mark == .notChecked)
        #expect(found.note?.contains("permission denied for schema crm") == true)
        #expect(EvidenceText.summary(of: evidence) == found.note)
    }

    /// A change of the structure reads the columns again, and the rows are not
    /// counted again for it.
    @Test func aChangeOfTheStructureDoesNotCountAgain() async {
        let server = ObjectServer(), state = makeState(driver: .sqlite, server)
        state.show(.overview)
        await state.waitUntilRead()
        state.schemaWasListed(.listed)
        state.readIfNeeded()
        await state.waitUntilRead()
        #expect(server.asked.count { $0 == .detail } == 2)
        #expect(server.asked.count { $0 == .stats } == 1)
    }

    // MARK: Failures

    @Test func aFailureKeepsWhatWasReadBefore() async {
        let server = ObjectServer(), state = makeState(server)
        state.show(.overview)
        await state.waitUntilRead()
        server.fail(.detail, with: DriverError.queryFailed(message: "permission denied", code: nil))
        state.read()
        await state.waitUntilRead()

        #expect(state.hasContent)
        #expect(!state.isGone)
        #expect(!state.isReading)
        #expect(state.failure?.message.contains("permission denied") == true)

        server.fail(.detail, with: nil)
        state.read()
        await state.waitUntilRead()
        #expect(state.failure == nil)
    }

    /// The columns are worth showing without the numbers.
    @Test func eachPartFailsOnItsOwn() async throws {
        let server = ObjectServer(), state = makeState(server)
        server.fail(.keys, with: DriverError.queryFailed(message: "no keys", code: nil))
        server.fail(.stats, with: DriverError.queryFailed(message: "no numbers", code: nil))
        state.show(.overview)
        await state.waitUntilRead()

        #expect(state.hasContent)
        #expect(state.failure == nil)
        #expect(state.keys.failure?.message.contains("no keys") == true)
        let rows = try #require(ObjectText.facts(of: state.object, on: .postgres, state.stats, isRead: true).first)
        #expect(rows.value == nil)
        #expect(rows.mark == .notChecked)
        #expect(rows.note?.contains("no numbers") == true)
    }

    /// Also without names of people beside them.
    @Test func theCommentsOfTheColumnsAreReadWhereTheEngineHasThem() async {
        for driver in [DriverID.postgres, .sqlite] {
            let server = ObjectServer(), state = makeState(driver: driver, server)
            var status = TableRules.Column(name: "status")
            status.comment = "open, paid or sent"
            server.change { $0.rules?.columns = [status] }
            state.show(.overview)
            await state.waitUntilRead()
            let isRead = driver == .postgres
            let comment: ObjectTabState.CommentReading = isRead ? .text("open, paid or sent") : .notRead
            #expect(state.comment(ofColumn: "status") == comment)
            #expect(server.asked.contains(.rules) == isRead && state.whyNoComments == nil)

            server.fail(.rules, with: DriverError.queryFailed(message: "no comments", code: nil))
            state.read()
            await state.waitUntilRead()
            #expect((state.whyNoComments?.contains("no comments") ?? false) == isRead)
        }
    }

    /// The page, the field and the check of the names take it from the same
    /// reading, whatever became of the numbers.
    @Test(arguments: [true, false])
    func theCommentOfTheTableDoesNotComeFromTheNumbers(hasNumbers: Bool) async {
        let server = ObjectServer(), state = makeState(server), refusal = DriverError.queryFailed(message: "refused", code: nil)
        server.change { $0.rules?.comment = "Orders" }
        server.fail(hasNumbers ? .rules : .stats, with: refusal)
        state.show(.overview)
        await state.waitUntilRead()
        #expect(state.comment == (hasNumbers ? .notRead : .text("Orders")))
        #expect((state.whyNoComment?.contains("refused") ?? false) == hasNumbers)
        #expect((state.stats.value?.comment != nil) == hasNumbers)
    }

    /// Those of the columns can be there without it.
    @Test func aCommentThatTheServerLeftOutIsSaidToBeMissing() async {
        let server = ObjectServer(), state = makeState(server)
        server.change { $0.rules?.unknown = ["comment"] }
        state.show(.overview)
        await state.waitUntilRead()
        #expect(state.comment == .notRead && state.whyNoComment == "The database did not give it.")
        #expect(state.whyNoComments == nil)
    }

    /// They take several statements, and the numbers are there before them.
    @Test func theNumbersDoNotWaitForTheComments() async throws {
        let server = ObjectServer(), state = makeState(server)
        server.ignore([.rules])
        state.show(.overview)
        try await wait { server.isHolding }
        #expect(state.stats.value != nil && !state.stats.isReading && state.whyNoComments == nil)
        server.answer()
        await state.waitUntilRead()
        #expect(state.comment(ofColumn: "status") == .absent)
    }

    /// The person ended the wait of the question before it.
    @Test(arguments: [ObjectServer.Question.keys, .stats])
    func commentsThatWereNotAskedForAreNotSaidToBeMissing(after question: ObjectServer.Question) async {
        let server = ObjectServer(), state = makeState(server)
        server.fail(question, with: ObjectReader.Refusal.waitWasStopped)
        state.show(.overview)
        await state.waitUntilRead()
        #expect(!server.asked.contains(.rules))
        #expect(state.whyNoComments == DriverError.cancelled.localizedDescription)
    }

    @Test(arguments: ObjectTabState.Section.allCases)
    func aDroppedObjectIsSaidToBeGone(_ section: ObjectTabState.Section) async {
        let server = ObjectServer(), state = makeState(at: section, server)
        state.show(section)
        await state.waitUntilRead()
        let failing: ObjectServer.Question = section == .overview ? .detail : .definition
        server.fail(failing, with: DriverError.queryFailed(message: "does not exist", code: nil))
        server.change { $0.isListed = false }
        state.read()
        await state.waitUntilRead()

        #expect(state.isGone)
        #expect(state.hasContent)
        #expect(!state.isReading)

        // Created again under the same name.
        server.fail(failing, with: nil)
        state.read()
        await state.waitUntilRead()
        #expect(!state.isGone)
    }

    /// `PRAGMA table_info` answers for a missing table with no rows.
    @Test func aTableWithoutColumnsIsLookedUp() async {
        let server = ObjectServer(), state = makeState(driver: .sqlite, server)
        server.change {
            $0.detail = ObjectSamples.detail("orders", [])
            $0.isListed = false
        }
        state.show(.overview)
        await state.waitUntilRead()
        #expect(server.asked == [.detail, .listing])
        #expect(state.isGone)
        #expect(!state.hasContent)
    }

    /// libSQL answers for a missing object with an empty text, which must not
    /// take the place of the definition that was read before.
    @Test func aDefinitionStaysWhenItsObjectIsGone() async {
        let server = ObjectServer(), state = makeState(at: .definition, driver: .libsql, server)
        state.show(.definition)
        await state.waitUntilRead()
        let text = state.definition.value, lines = state.lineCount
        server.change {
            $0.definition = ""
            $0.isListed = false
        }
        state.read()
        await state.waitUntilRead()
        #expect(state.isGone)
        #expect(state.definition.value == text)
        #expect(state.lineCount == lines)
        #expect(state.canCopy)

        // Listed, and without a text.
        server.change { $0.isListed = true }
        state.read()
        await state.waitUntilRead()
        #expect(!state.isGone)
        #expect(state.definition.value?.isEmpty == true)
        #expect(!state.canCopy)
    }

    /// A server that answers nothing has not said that the object is gone.
    @Test func aLostConnectionIsNotADroppedObject() async {
        let server = ObjectServer(), state = makeState(server)
        server.fail(.definition, with: DriverError.notConnected)
        server.fail(.listing, with: DriverError.notConnected)
        state.show(.definition)
        await state.waitUntilRead()
        #expect(!state.isGone)
        #expect(state.failure != nil)
    }

    // MARK: The definition

    /// On a slow server the text arrives while somebody types elsewhere.
    @Test(arguments: [true, false])
    func theDefinitionTakesTheKeyboardOnlyWhereItStillIs(_ hasMoved: Bool) async {
        final class Text {}
        let first = Text(), second = Text()
        let server = ObjectServer(), keyboard = Keyboard(ObjectIdentifier(first))
        let state = ObjectTabState(
            ObjectSamples.object(), at: .definition, driver: .postgres, database: "shop", reader: server.reader,
            pasteboard: .withUniqueName(), typedIn: { keyboard.text }
        )
        state.show(.definition)
        #expect(state.wantsFocus)
        if hasMoved { keyboard.text = ObjectIdentifier(second) }
        await state.waitUntilRead()
        #expect(state.wantsFocus == !hasMoved)
        withExtendedLifetime((first, second)) {}
    }

    @MainActor
    private final class Keyboard {
        var text: ObjectIdentifier?

        init(_ text: ObjectIdentifier?) { self.text = text }
    }

    @Test func theDefinitionIsCopiedAndSaved() async throws {
        let server = ObjectServer(), pasteboard = NSPasteboard.withUniqueName()
        let state = makeState(at: .definition, server, pasteboard: pasteboard)
        #expect(!state.canCopy)
        state.show(.definition)
        await state.waitUntilRead()
        let text = try #require(state.definition.value)

        state.copyDefinition()
        #expect(pasteboard.string(forType: .string) == text)
        #expect(state.message == "Definition copied.")

        let file = FileManager.default.temporaryDirectory.appendingPathComponent("berry-ddl-\(UUID().uuidString).sql")
        defer { try? FileManager.default.removeItem(at: file) }
        var proposed: String?
        state.saveDefinition {
            proposed = $0
            return nil
        }
        #expect(proposed == "orders")
        #expect(state.message == "Definition copied.")
        state.saveDefinition { _ in file }
        #expect(try String(contentsOf: file, encoding: .utf8) == text + "\n")
        #expect(state.message == "Saved as \(file.lastPathComponent).")

        state.saveDefinition { _ in URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)/orders.sql") }
        #expect(state.message?.hasPrefix("Saved") == false)

        // It was about the definition.
        state.section = .overview
        #expect(state.message == nil)
        await state.waitUntilRead()
    }

    @Test(arguments: [("", 1), ("a", 1), ("a\nb", 2), ("a\r\nb\n", 3)])
    func linesAreCountedAsTheEditorNumbersThem(_ text: String, _ count: Int) {
        #expect(ObjectTabState.lines(in: text) == count)
    }
}

@MainActor
@Suite("Page of an object")
struct ObjectPageTests {
    /// The page has several lists in one lazy stack. A row that is not drawn
    /// leaves the same picture whatever its name is.
    @Test func everyListDrawsItsRows() async throws {
        func picture(after settle: Duration, index: String = "a", key: String = "b", column: String = "c") async throws -> Data {
            let server = ObjectServer()
            server.change {
                $0.detail = ObjectSamples.detail(
                    "orders", [ObjectSamples.column(column, "integer")], indexes: [IndexInfo(name: index, isUnique: true, columns: ["id"])]
                )
                $0.keys = [ObjectSamples.key("orders", ["id"], to: key)]
            }
            let state = ObjectTabState(
                ObjectSamples.object(), at: .overview, driver: .postgres, database: "shop", reader: server.reader,
                isTransactionOpen: { false }, pasteboard: .withUniqueName(), now: { ObjectSamples.day }
            )
            state.show(.overview)
            await state.waitUntilRead()
            state.wantsFocus = false
            let page = ObjectTabView(state: state, isConnectionLost: false) { _ in }
            let bitmap = try await ViewSnapshot.picture(of: page, size: CGSize(width: 900, height: 900), settle: settle)
            return try #require(bitmap.tiffRepresentation)
        }
        // A busy machine needs longer until a page is as it stays, and two
        // pictures can agree before that. So all of them are drawn again.
        var wrong: [String] = []
        for settle in [400, 800, 1_600, 3_200, 6_400].map({ Duration.milliseconds($0) }) {
            let first = try await picture(after: settle)
            wrong = []
            if try await picture(after: settle) != first { wrong.append("the same page has to give the same picture") }
            if try await picture(after: settle, index: "another") == first { wrong.append("the row of an index is not drawn") }
            if try await picture(after: settle, key: "another") == first { wrong.append("the row of a key is not drawn") }
            if try await picture(after: settle, column: "another") == first { wrong.append("the row of a column is not drawn") }
            if wrong.isEmpty { return }
        }
        Issue.record("\(wrong.joined(separator: ", "))")
    }
}

@Suite("Texts of an object tab")
struct ObjectTextTests {
    private func facts(
        _ driver: DriverID, _ stats: TableStats, _ kind: SchemaObjectKind = .table, at date: Date = ObjectSamples.day
    ) -> [ObjectFact] {
        var reading = ObjectReading<TableStats>()
        reading.finish(stats, at: date)
        return ObjectText.facts(of: ObjectSamples.object("orders", kind), on: driver, reading, isRead: true)
    }

    private func stats(
        rows: Int64? = 1_500, size: Int64? = 1_024, engine: String? = nil, undoes: Bool? = nil, comment: String? = nil,
        _ evidence: Evidence = Evidence(count: .estimate, source: .statistics(.notGiven))
    ) -> TableStats {
        TableStats(
            estimatedRowCount: rows, sizeBytes: size, engine: engine, engineSupportsTransactions: undoes, comment: comment,
            rowEvidence: evidence
        )
    }

    private static let counted = Evidence(count: .exact, source: .query, rowsRead: 1_500)

    @Test func aNumberSaysWhetherItIsAnEstimate() {
        #expect(facts(.sqlite, stats(Self.counted)).map(\.mark) == [.measured, .measured])
        #expect(facts(.postgres, stats(comment: "x")).map(\.mark) == [.estimated, .measured])
        #expect(facts(.mysql, stats(engine: "InnoDB", undoes: true, comment: "x")).map(\.mark) == [.estimated, .estimated, nil])
        #expect(facts(.libsql, stats(size: nil)).map(\.kind) == [.rows])
        #expect(facts(.dynamodb, stats()).map(\.mark) == [.estimated, .estimated])
    }

    /// The numbers are minutes or hours older than the columns when the rows
    /// were counted before.
    @Test func aNumberSaysWhenItWasRead() throws {
        let now = ObjectSamples.day.addingTimeInterval(60)
        for fact in facts(.sqlite, stats(Self.counted)) {
            #expect(fact.readAt == ObjectSamples.day)
            let note = try #require(fact.note), detail = try #require(fact.detail(now: now))
            #expect(detail == note + " · " + ReadTime.text(ObjectSamples.day, now: now))
        }
    }

    /// The numbers come a moment after the columns, whose time stands at the
    /// bottom. The same minute is not said again.
    @Test func aTimeThatIsOnThePageIsNotSaidAgain() throws {
        // At noon, so that no time zone puts a minute into the next day.
        let read = ObjectSamples.day.addingTimeInterval(12 * 3_600), now = read.addingTimeInterval(600)
        let rows = try #require(facts(.sqlite, stats(Self.counted), at: read.addingTimeInterval(20)).first)
        #expect(rows.detail(now: now, besides: read) == "Counted")
        #expect(rows.spoken(now: now, besides: read).hasSuffix("Counted"))
        let time = ReadTime.text(read.addingTimeInterval(20), now: now), earlier = read.addingTimeInterval(-120)
        #expect(rows.detail(now: now, besides: earlier) == "Counted · " + time)
        #expect(rows.spoken(now: now, besides: earlier).hasSuffix("Read at " + time))
        #expect(rows.detail(now: now) == "Counted · " + time)
    }

    /// The day is said when it is another one.
    @Test func aTimeOfAnotherDaySaysTheDay() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        let locale = Locale(identifier: "en_US")
        func text(_ hours: Double) -> String {
            ReadTime.text(ObjectSamples.day, now: ObjectSamples.day.addingTimeInterval(hours * 3_600), calendar: calendar, locale: locale)
        }
        #expect(!text(1).contains("2026"))
        #expect(text(25).contains("2026"))
        #expect(text(25).hasSuffix(text(1)))
    }

    /// The tiles have their places before the numbers are there.
    @Test(arguments: [(DriverID.postgres, 2), (.mysql, 3), (.sqlite, 2), (.libsql, 1), (.dynamodb, 2)])
    func nothingMovesWhenTheNumbersCome(_ driver: DriverID, _ count: Int) {
        var reading = ObjectReading<TableStats>()
        reading.begin()
        let before = ObjectText.facts(of: ObjectSamples.object(), on: driver, reading, isRead: true)
        #expect(before.count == count)
        #expect(before.allSatisfy { $0.value == nil && $0.note != nil })
        #expect(facts(driver, stats(engine: "InnoDB")).map(\.kind) == before.map(\.kind))
    }

    /// The parent holds no rows, so whose they are has to be said.
    @Test func thePartitionsOfATableAreNamed() {
        let stats = TableStats(estimatedRowCount: 1_500, sizeBytes: 1_024, engine: nil, comment: nil, partitionCount: 12)
        #expect(facts(.postgres, stats).map(\.note) == ["Estimate for all partitions (12)", "Measured, with its indexes, all partitions (12)"])
    }

    private func lines(_ evidence: Evidence, now: Date) -> [String] {
        EvidenceText.lines(of: evidence, now: now).map { $0.label + ": " + $0.value }
    }

    /// A date that the server does not give is said to be missing.
    @Test func anEstimateSaysHowOldItsStatisticsAre() throws {
        let now = ObjectSamples.day.addingTimeInterval(60), refreshed = ObjectSamples.day.addingTimeInterval(-40 * 86_400)
        let source = "Source: Statistics that the server keeps", read = "Read at: " + ReadTime.text(ObjectSamples.day, now: now)
        let ages: [(Evidence.Age, [String])] = [
            (.refreshed(refreshed), ["Statistics from: " + ReadTime.text(refreshed, now: now)]),
            (.notGiven, ["Statistics from: The server does not say"]),
            (.aboutSixHours, ["Statistics from: About the last six hours"]),
            (.approximate, []),
        ]
        for (age, line) in ages {
            let found = try #require(facts(.postgres, stats(Evidence(count: .estimate, source: .statistics(age)))).first?.evidence)
            #expect(found.mark == .estimated)
            #expect(EvidenceText.summary(of: found) == "This is an estimate, not a count. The real number can be higher or lower.")
            #expect(lines(found, now: now) == [source] + line + [read])
        }
    }

    /// Also for statistics of today: a large import can have come after them.
    @Test func anEstimateSaysWhatRefreshesIt() {
        func note(_ age: Evidence.Age, isKept: Bool = false, _ command: String?) -> String? {
            let evidence = Evidence(count: .estimate, source: .statistics(age), isKeptForADay: isKept, refreshCommand: command)
            return EvidenceText.note(on: evidence)
        }
        #expect(note(.refreshed(ObjectSamples.day), "ANALYZE") == "ANALYZE refreshes this number.")
        #expect(note(.notGiven, isKept: true, "ANALYZE TABLE") == "The server can keep this number for up to a day. ANALYZE TABLE refreshes this number.")
        #expect(note(.approximate, nil) == "The server calls this number approximate and gives no time for it.")
        #expect(note(.aboutSixHours, nil) == nil)
    }

    @Test func aMissingNumberIsAskedAboutAsMissing() {
        #expect(EvidenceText.question(about: Evidence(count: .notCounted, reason: .failed("permission denied"))) == "Why is this not known?")
        #expect(EvidenceText.question(about: Evidence(count: .estimate, source: .statistics(.approximate))) == "How is this known?")
    }

    /// The size says how it is known as the rows do.
    @Test func theSizeSaysHowItIsKnown() throws {
        let now = ObjectSamples.day.addingTimeInterval(60), read = "Read at: " + ReadTime.text(ObjectSamples.day, now: now)
        for (driver, note) in [(DriverID.postgres, "Measured, with its indexes"), (.sqlserver, "Measured, with its indexes"), (.sqlite, "Measured, without its indexes")] {
            let size = try #require(facts(driver, stats()).first { $0.kind == .size }), evidence = try #require(size.evidence)
            #expect(size.note == note && size.mark == .measured)
            #expect(EvidenceText.summary(of: evidence) == "This is the space that the table takes, measured and not estimated.")
            #expect(lines(evidence, now: now) == ["Source: What the database measures of the stored data", read])
            #expect(EvidenceText.note(on: evidence) == nil)
        }
        let kept = Evidence(count: .estimate, source: .statistics(.notGiven), isKeptForADay: true, refreshCommand: "ANALYZE TABLE")
        let hourly = Evidence(count: .estimate, source: .statistics(.aboutSixHours))
        for (driver, rows, age, note) in [
            (DriverID.mysql, kept, "The server does not say", "The server can keep this number for up to a day. ANALYZE TABLE refreshes this number."),
            (.dynamodb, hourly, "About the last six hours", nil),
        ] as [(DriverID, Evidence, String, String?)] {
            let size = try #require(facts(driver, stats(rows)).first { $0.kind == .size }), evidence = try #require(size.evidence)
            #expect(size.mark == .estimated)
            #expect(EvidenceText.summary(of: evidence) == "This is an estimate. The real size can be higher or lower.")
            #expect(lines(evidence, now: now) == ["Source: Statistics that the server keeps", "Statistics from: " + age, read])
            #expect(EvidenceText.note(on: evidence) == note)
        }
        // Why there is none stands with the rows.
        #expect(facts(.postgres, stats(size: nil)).first { $0.kind == .size }?.evidence == nil)
    }

    /// An empty table is no estimate.
    @Test func aTableThatStoresNothingHasNoRows() throws {
        let rows = try #require(facts(.postgres, stats(rows: 0, size: 0, Evidence(count: .exact, source: .emptyStorage))).first)
        let evidence = try #require(rows.evidence)
        #expect(rows.value == "0")
        #expect(rows.mark == .measured)
        #expect(rows.note == "No data is stored")
        #expect(EvidenceText.summary(of: evidence) == "No data is stored, so there are no rows.")
        #expect(evidence.source == .emptyStorage)
        #expect(EvidenceText.note(on: evidence) == nil)
    }

    /// MyISAM counts its rows, so the number is not called an estimate.
    @Test func aCountThatTheTableKeepsIsNotCalledAnEstimate() throws {
        let kept = Evidence(count: .estimate, source: .tableCount, isKeptForADay: true, refreshCommand: "ANALYZE TABLE")
        let rows = try #require(facts(.mysql, stats(engine: "MyISAM", undoes: false, kept)).first), evidence = try #require(rows.evidence)
        #expect(rows.note == "A count that the table keeps")
        #expect(EvidenceText.summary(of: evidence) == "This count was not made just now, so the number can have changed.")
        #expect(EvidenceText.lines(of: evidence).map(\.label) == ["Source", "Read at"])
    }

    /// A panel that would only repeat the words is not offered.
    @Test func onlyAPanelThatSaysMoreIsOffered() {
        let repeated: [Evidence.Reason] = [
            .onlyWhenAsked, .readsWholeTable, .tookTooLong, .stopped, .runsView, .viewHoldsNoRows, .noStatistics, .notGiven,
            .stoppedByServer, .connectionLost, .cannotCompare, .serverError(code: "42501"),
            .rowsNotChecked, .rowsCheckedInPart, .tableChanged,
        ]
        for reason in repeated { #expect(!EvidenceText.hasPanel(Evidence(count: .notCounted, reason: reason)), "\(reason)") }
        #expect(EvidenceText.hasPanel(Evidence(count: .notCounted, reason: .failed("disk I/O error"))))
        #expect(EvidenceText.hasPanel(Evidence(count: .atLeast, source: .query, rowsRead: 7, reason: .stopped)))
        let view = facts(.postgres, stats(rows: nil, size: 0), .view).first
        #expect(view?.note == "A view holds no rows of its own")
        #expect(view?.evidence == nil)
    }

    /// The words of the server stand once, with the rows, and can be copied.
    @Test func aTableThatCannotBeOpenedShowsWhatTheServerSays() throws {
        let unopened = Evidence(count: .notCounted, reason: .failed("Incorrect file format 't'"))
        let found = facts(.mysql, stats(rows: nil, size: nil, engine: "MyISAM", undoes: false, unopened))
        #expect(found.map(\.note) == ["Not read: Incorrect file format 't'", "Not read", "Cannot undo changes"])
        #expect(found.first?.value == nil && found.first?.mark == .notChecked)
        let evidence = try #require(found.first?.evidence)
        #expect(EvidenceText.hasPanel(evidence))
    }

    /// A count has no statistics to date.
    @Test func aCountSaysHowManyRowsWereRead() throws {
        let found = try #require(facts(.sqlite, stats(Self.counted)).first?.evidence)
        #expect(EvidenceText.summary(of: found) == "Every row was counted.")
        let lines = EvidenceText.lines(of: found, now: ObjectSamples.day)
        #expect(lines.map(\.label) == ["Source", "Rows read", "Read at"])
        #expect(lines[1].value == 1_500.formatted())
    }

    private static func sample(_ kind: Evidence.SampleKind?, rows: Int64? = 50_000) -> Evidence {
        Evidence(count: .sample, source: .query, readAt: ObjectSamples.day, rowsRead: rows, sampleKind: kind)
    }

    @Test func aSampleSaysHowManyRowsWereRead() {
        let rows = 50_000.formatted()
        #expect(EvidenceText.summary(of: Self.sample(.pages)) == "Taken from a sample of \(rows) rows. The rest of the table was not read.")
        #expect(EvidenceText.summary(of: Self.sample(.pages, rows: nil)) == "Taken from a sample. The rest of the table was not read.")
        let day = ObjectSamples.day
        #expect(lines(Self.sample(.pages), now: day)
            == ["Source: A query that reads some of the rows", "Rows read: " + rows, "Read at: " + ReadTime.text(day, now: day)])
    }

    @Test func aSampleSaysWhatItCanMiss() {
        #expect(EvidenceText.note(on: Self.sample(.pages))?.contains("whole pages of storage") == true)
        #expect(EvidenceText.note(on: Self.sample(.spreadByKey))?.contains("large gaps") == true)
        #expect(EvidenceText.note(on: Self.sample(.firstAndLast))?.contains("nothing from between them") == true)
        #expect(EvidenceText.note(on: Self.sample(.first))?.contains("mostly old ones") == true)
        let uncommitted = EvidenceText.note(on: Self.sample(.pagesUncommitted))
        #expect(uncommitted?.contains("whole pages of storage") == true && uncommitted?.contains("not committed yet") == true)
        #expect(EvidenceText.note(on: Self.sample(.unknown)) == "This version of BerryDB does not know how the rows were chosen.")
        #expect(EvidenceText.note(on: Self.sample(nil)) == nil)
    }

    /// It holds a part of the places it was to be read at, and is no count.
    @Test func aSampleThatEndedEarlySaysSoFirst() {
        func note(_ kind: Evidence.SampleKind, _ reason: Evidence.Reason) -> String? {
            EvidenceText.note(on: Evidence(count: .sample, source: .query, rowsRead: 10_000, sampleKind: kind, reason: reason))
        }
        #expect(note(.spreadByKey, .connectionLost) == "The sample ended early. The connection to the server was lost. "
            + "It was to be read at evenly spaced places between the smallest and the largest key, and some of them are missing.")
        #expect(note(.firstAndLast, .tookTooLong) == "The sample ended early, because it took too long. "
            + "It was to have the first and the last rows in the order of the key, and some of them are missing.")
        #expect(note(.first, .stopped) == "The sample was stopped before its end. "
            + "The sample is the rows that came first, which can be mostly old ones.")
        for reason in [Evidence.Reason.stopped, .tookTooLong, .stoppedByServer, .connectionLost, .serverError(code: nil)] {
            let evidence = Evidence(count: .sample, source: .query, rowsRead: 10_000, sampleKind: .pages, reason: reason)
            #expect(!EvidenceText.reason(of: evidence).contains("Counted"), "\(reason)")
            #expect(EvidenceText.note(on: evidence)?.lowercased().contains("counted") == false, "\(reason)")
        }
    }

    @Test func aSampleIsNotMeasuredInFull() throws {
        #expect(Self.sample(.first).mark == .estimated)
        let rows = try #require(facts(.postgres, stats(Self.sample(.pages))).first)
        #expect(rows.mark == .estimated && rows.note == "From a sample" && rows.evidence?.sampleKind == .pages)
    }

    /// One that was stopped keeps both times too.
    @Test func aReadingInPartsNamesBothTimes() {
        let end = ObjectSamples.day, start = end.addingTimeInterval(-28 * 60), now = end.addingTimeInterval(60)
        let whole = Evidence(count: .exact, source: .query, readAt: end, readFrom: start, rowsRead: 9)
        #expect(EvidenceText.summary(of: whole) == "The table was read to its end.")
        let note = "Read in parts from \(ReadTime.text(start, now: now)) to \(ReadTime.text(end, now: now)). "
            + "Rows that changed meanwhile can be counted twice or not at all."
        #expect(EvidenceText.note(on: whole, now: now) == note)
        #expect(EvidenceText.lines(of: whole, now: now).map(\.label) == ["Source", "Rows read"])
        let stopped = Evidence(count: .atLeast, source: .query, readAt: end, readFrom: start, rowsRead: 4, reason: .stopped)
        #expect(EvidenceText.summary(of: stopped) == "The count ended early, so there can be more rows.")
        #expect(EvidenceText.note(on: stopped, now: now) == note)
        #expect(EvidenceText.reason(of: stopped) == "Counted up to here, then stopped")
    }

    @Test func aSourceOfALaterVersionIsNotExplained() {
        for count in [Evidence.Count.exact, .estimate, .atLeast, .sample] {
            let evidence = Evidence(count: count, source: .unknown, readAt: ObjectSamples.day)
            #expect(EvidenceText.lines(of: evidence).first?.value == "Not known to this version of BerryDB")
        }
        for count in [Evidence.Count.exact, .estimate] {
            #expect(EvidenceText.summary(of: Evidence(count: count, source: .unknown)) == "This version of BerryDB does not know how this was read.")
        }
        // That there can be more is known all the same.
        #expect(EvidenceText.summary(of: Evidence(count: .atLeast, source: .unknown)) == "The count ended early, so there can be more rows.")
        #expect(EvidenceText.summary(of: Evidence(count: .sample, source: .unknown)) == "Taken from a sample. The rest of the table was not read.")
    }

    /// What a finding rests on is mostly no count of rows.
    @Test func catalogEvidenceDoesNotTalkOfRows() {
        let day = ObjectSamples.day, since = ReadTime.text(day)
        let cases: [(Evidence.Source, Evidence.Count, String, String)] = [
            (.catalog, .exact, "Read from the catalog of the server.", "The catalog of the server"),
            (.catalog, .estimate, "Read from the catalog of the server, which may be behind.", "The catalog of the server"),
            (.counters(since: day), .exact, "Counted by the server since \(since).", "Counters of the server"),
            (.counters(since: nil), .exact, "Counted by the server, which does not say for certain since when.", "Counters of the server"),
            (.counters(since: day), .estimate, "An estimate that the server has kept since \(since).", "Counters of the server"),
            (
                .counters(since: nil), .estimate,
                "An estimate from the counters of the server, which does not say for certain since when it counts.", "Counters of the server"
            ),
            (.names, .estimate, "Concluded from names and types. Nothing was compared.", "Names and types of the columns"),
            (
                .definitionText, .estimate, "BerryDB found this in the text of the definition. The server did not confirm it.",
                "The text of the definition"
            ),
        ]
        for (source, count, summary, origin) in cases {
            let evidence = Evidence(count: count, source: source, readAt: day)
            #expect(EvidenceText.summary(of: evidence) == summary)
            #expect(lines(evidence, now: day) == ["Source: " + origin, "Read at: " + ReadTime.text(day, now: day)])
            #expect(!summary.contains("row") && EvidenceText.hasPanel(evidence))
        }
    }

    /// Only what the server answers has the mark of a measured thing.
    @Test func definitionTextIsNotMeasured() {
        func use(_ basis: RoutineUse.Basis) -> Evidence {
            RoutineUse(target: .object(TableRef(database: "shop", name: "orders")), action: .writes, basis: basis).evidence(readAt: ObjectSamples.day)
        }
        #expect(use(.text).mark == .estimated)
        #expect(use(.server).mark == .measured)
        for count in [Evidence.Count.exact, .estimate, .atLeast, .sample] {
            #expect(Evidence(count: count, source: .definitionText).mark == .estimated, "\(count)")
        }
        #expect(Evidence(count: .notCounted, source: .definitionText, reason: .notGiven).mark == .notChecked)
    }

    @Test func whatWasNotCheckedSaysWhy() {
        func reason(_ reason: Evidence.Reason) -> String { EvidenceText.summary(of: Evidence(count: .notCounted, source: .catalog, reason: reason)) }
        #expect(reason(.missingRight("VIEW SERVER STATE")) == "This login lacks VIEW SERVER STATE, so the server does not give this.")
        #expect(reason(.serverDoesNotCount("track_counts = off")) == "The server does not count this: track_counts = off")
        #expect(reason(.engineHasNone) == "This kind of database does not record this")
    }

    /// Without statistics PostgreSQL has no number, and ANALYZE makes one.
    @Test func missingStatisticsAreNamed() throws {
        let table = try #require(facts(.postgres, stats(rows: nil)).first)
        #expect(table.value == nil)
        #expect(table.note == "Statistics are missing. ANALYZE collects them.")
        let view = try #require(facts(.postgres, stats(rows: nil, size: 0), .view).first)
        #expect(view.note == "A view holds no rows of its own")
        // A materialized one is stored.
        #expect(facts(.postgres, stats(rows: nil), .view).first?.note == table.note)
        #expect(facts(.mysql, stats(rows: nil)).first?.note == "The database gives no number")
    }

    /// Never a dash without a reason.
    @Test func whatTheServerDidNotGiveIsSaid() {
        for driver in [DriverID.postgres, .mysql, .sqlserver, .sqlite, .libsql, .dynamodb] {
            for fact in facts(driver, stats(rows: nil, size: nil)) {
                #expect(fact.value == nil)
                #expect(fact.note?.isEmpty == false, "\(driver) \(fact.kind)")
            }
        }
    }

    @Test func anEngineThatCannotUndoSaysSo() throws {
        let myISAM = try #require(facts(.mysql, stats(engine: "MyISAM", undoes: false)).first { $0.kind == .engine })
        #expect(myISAM.note == "Cannot undo changes")
        let innoDB = try #require(facts(.mysql, stats(engine: "InnoDB", undoes: true)).first { $0.kind == .engine })
        #expect(innoDB.note == nil)
        #expect(!facts(.postgres, stats(engine: "heap")).contains { $0.kind == .engine })
    }

    @Test func theLineBelowTheNameSaysWhatItIsAndWhere() {
        let table = ObjectSamples.object(schema: "sales")
        #expect(ObjectText.place(of: table, in: "shop") == ["Table", "sales", "shop"])
        // The schema of MySQL is the database.
        #expect(ObjectText.place(of: table, in: "sales") == ["Table", "sales"])
        #expect(ObjectText.place(of: ObjectSamples.object("v", .view, schema: nil), in: "shop.db") == ["View", "shop.db"])
        #expect(ObjectText.path(of: table, in: "shop") == "shop › sales › orders")
        #expect(ObjectText.path(of: table, in: "sales") == "sales › orders")
        #expect(ObjectText.path(of: ObjectSamples.object(schema: nil), in: "shop.db") == "shop.db › orders")
    }

    /// Two in the narrowest pane, and all of them side by side where there is
    /// room, instead of a tall column that pushes the page down.
    @Test(arguments: [(320, 3, 2), (320, 1, 1), (640, 3, 3), (1_600, 3, 3), (100, 3, 1), (0, 3, 1)])
    func theFactsUseTheWidth(_ width: Int, _ count: Int, _ columns: Int) {
        #expect(ObjectListWidths(total: CGFloat(width)).factColumns(for: count) == columns)
    }

    @Test func theAttributesOfDynamoDBAreThoseOfItsKeys() {
        #expect(ObjectPart.columns.title(on: .dynamodb) == "Key Attributes")
        #expect(ObjectPart.columns.title(on: .postgres) == "Columns")
    }

    @Test func theRulesOfAKeyLeaveOutTheOrdinary() {
        let plain = ObjectSamples.key("a", ["b_id"], to: "b")
        #expect(ObjectText.rules(of: plain) == "a_b_id_fkey")
        let loose = ObjectSamples.key("a", ["b_id"], to: "b", onDelete: .setNull, isEnforced: false, isValidated: false)
        #expect(ObjectText.rules(of: loose) == "a_b_id_fkey · ON DELETE SET NULL · Not enforced · Existing rows not checked")
    }

    /// A key of two columns is one line, and one column of it the server does
    /// not name makes the list useless.
    @Test func theColumnsOfAKeyStayTogether() {
        let both = ObjectSamples.key("lines", ["order_id", "shop_id"], to: "orders", ["id", "shop"])
        #expect(ObjectText.columns(both.pairs.map(\.column)) == "(order_id, shop_id)")
        #expect(ObjectText.referenced(by: both) == "(id, shop)")
        let cut = ForeignKeyConstraint(
            source: both.source, target: both.target, name: "cut", ordinal: 0, pairs: Array(both.pairs.prefix(1)), isWhole: false,
            isEnforced: true, isValidated: nil
        )
        #expect(ObjectText.columns(cut.pairs.map(\.column), of: cut) == "(order_id, …)" && ObjectText.referenced(by: cut) == "(id, …)")
        #expect(ObjectText.referenced(by: ObjectSamples.key("lines", ["order_id"], to: nil, nil)) == nil)
        let other = TableRef(database: "sales", name: "orders")
        #expect(ObjectText.name(of: other, besides: ObjectSamples.object(schema: "sales")) == "orders")
        #expect(ObjectText.name(of: other, besides: ObjectSamples.object(schema: "public")) == "sales.orders")
    }

    @Test func aColumnSaysWhichKeysItIsPartOf() {
        let keys = ObjectKeys(ObjectSamples.orderKeys, of: TableRef(database: "public", name: "orders"))
        let roles = ObjectSamples.orders.columns.map { ObjectText.role(of: $0, in: ObjectSamples.orders, keys: keys) }
        #expect(roles == ["Primary key", "Foreign key", nil, nil, nil])
    }
}
