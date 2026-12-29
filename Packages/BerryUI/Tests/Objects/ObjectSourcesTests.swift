import BerryDriverKit
import BerryDriverMySQL
import BerryDriverTestKit
import BerryGraph
import Foundation
import Synchronization
import Testing

@testable import BerryCore
@testable import BerryUI

/// Where the columns of a view come from, on its page.
@MainActor
@Suite("Sources of view columns on the page")
struct ObjectSourcesTests {
    private static let object = ObjectSamples.object("daily_revenue", .view)
    private static let refused = DriverError.queryFailed(message: "no answer", code: nil)
    private static let notFollowed = "Some sources can be views themselves. What is behind them was not checked."
    private static let notFollowedOnProduction =
        "Some sources can be views themselves. What is behind them was not checked, because the connection is labelled Production."

    private func makeState(
        of object: SchemaObject = object, at section: ObjectTabState.Section = .overview, driver: DriverID = .postgres,
        isProduction: Bool = false, followLimit: Duration = hangLimit, _ server: ObjectServer
    ) -> ObjectTabState {
        ObjectTabState(
            object, at: section, driver: driver, database: "shop", reader: server.reader,
            isTransactionOpen: { server.isTransactionOpen }, isProduction: { isProduction || server.isProduction }, pasteboard: .withUniqueName(),
            followLimit: followLimit, now: { ObjectSamples.day }
        )
    }

    /// Answers for `daily_revenue`, which reads `open_orders`.
    private func makeServer() -> ObjectServer {
        let server = ObjectServer()
        server.change {
            $0.sources = ObjectSamples.sources
            $0.listed = ObjectSamples.listed
        }
        return server
    }

    /// `daily_revenue` reads `open_orders` and `totals`, which are both views.
    private func makeServerWithTwoViewsBehind() -> ObjectServer {
        let server = makeServer()
        server.change {
            $0.sources?["daily_revenue"] = ViewColumns(placed: [
                ("day", Self.step(Self.table("open_orders"), "placed_at")), ("total", Self.step(Self.table("totals"), "sum")),
            ])
            $0.listed[Self.table("totals")] = .view
        }
        return server
    }

    private func waitUntilHeld(_ server: ObjectServer) async throws {
        let deadline = ContinuousClock.now + hangLimit
        while !server.isHolding, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        try #require(server.isHolding)
    }

    private static func table(_ name: String, in schema: String? = "public", catalog: String? = nil) -> TableRef {
        TableRef(database: schema, name: name, catalog: catalog)
    }

    /// What is known once each of `others` has answered. `orders` is a table.
    private static func sources(_ columns: ViewColumns, _ others: [TableRef: ViewColumns] = [:], end: ObjectSources.End? = nil) -> ObjectSources {
        var kinds = others.mapValues { _ in SchemaObjectKind.view }
        kinds[table("orders")] = .table
        var paths = ViewColumnPaths(of: table("daily_revenue"), columns, kinds: kinds)
        while let answer = paths.next.flatMap({ others[$0] }) { paths.add(answer) }
        return ObjectSources(paths, end: end)
    }

    private static func step(_ table: TableRef, _ column: String) -> ViewColumns.Origin { .column(ViewColumnStep(table: table, column: column)) }

    // MARK: Reading

    @Test func eachViewIsAskedOnceAndLast() async {
        let server = makeServer(), state = makeState(server)
        state.show(.overview)
        await state.waitUntilRead()
        #expect(server.asked == [.detail, .stats, .rules, .sources, .sourcesBehind] && server.askedViews == ["daily_revenue", "open_orders"])
        #expect(state.source(ofColumn: "day") == "orders.placed_at through open_orders")
        #expect(state.source(ofColumn: "total") == "Computed, or from several columns")
        #expect(state.sourceTable(ofColumn: "day") == Self.table("orders") && state.sourceTable(ofColumn: "total") == nil)
        #expect(state.sourceNotes.isEmpty && !state.offersSources && !state.isReading)
    }

    @Test func aTableIsNotAsked() async {
        let server = makeServer(), state = makeState(of: ObjectSamples.object(), server)
        state.show(.overview)
        await state.waitUntilRead()
        #expect(server.askedViews.isEmpty && state.sourceNotes.isEmpty && state.source(ofColumn: "id") == nil && !state.showsSources)
    }

    /// The rest of the page and the sources of its own view do not wait for
    /// the views behind, and nothing is called missing meanwhile.
    @Test func theSourcesAreShownBeforeOtherViewsAnswer() async throws {
        let server = makeServer(), state = makeState(server)
        server.ignore([.sourcesBehind])
        state.show(.overview)
        try await waitUntilHeld(server)
        #expect(state.source(ofColumn: "day") == "open_orders.placed_at" && state.sourceNotes.isEmpty && state.isReading)
        #expect(state.stats.value != nil && state.rules.value != nil)
        server.answer()
        await state.waitUntilRead()
        #expect(state.source(ofColumn: "day") == "orders.placed_at through open_orders" && !state.isReading)
    }

    @Test(arguments: [DriverError.queryFailed(message: "no answer", code: nil), .connectionLost("lost")])
    func aViewFurtherDownFailsAlone(_ error: DriverError) async {
        let server = makeServer(), state = makeState(server)
        server.fail(.sourcesBehind, with: error)
        state.show(.overview)
        await state.waitUntilRead()
        #expect(state.source(ofColumn: "day") == "open_orders.placed_at" && state.sources.failure == nil && state.failure == nil)
        #expect(state.sourceNotes.map(\.text) == ["What is behind open_orders was not checked: " + QueryFailure(error).message])
    }

    /// The drivers say `.cancelled` for a statement that the server stopped
    /// for its time, which nobody cancelled.
    @Test func aTimeLimitOfTheServerIsNoCancel() async {
        let reason = "The server did not answer in time."
        #expect(reason != QueryFailure(DriverError.cancelled).message)
        for (question, note) in [
            (ObjectServer.Question.sources, "Sources of the columns not checked: "), (.sourcesBehind, "What is behind open_orders was not checked: "),
        ] {
            let server = makeServer(), state = makeState(server)
            server.fail(question, with: DriverError.cancelled)
            state.show(.overview)
            await state.waitUntilRead()
            #expect(state.sourceNotes.map(\.text) == [note + reason] && !state.isReading)
        }
    }

    /// The next one would wait as long. What is behind it has no reason of its
    /// own.
    @Test func noOtherViewIsAskedAfterAFailure() async {
        let server = makeServerWithTwoViewsBehind(), state = makeState(server)
        server.fail(.sourcesBehind, with: Self.refused)
        state.show(.overview)
        await state.waitUntilRead()
        #expect(server.askedViews == ["daily_revenue", "open_orders"] && state.source(ofColumn: "total") == "totals.sum")
        #expect(state.sourceNotes.map(\.text) == ["What is behind open_orders was not checked: no answer", Self.notFollowed])
    }

    @Test func otherViewsAreAskedForALimitedTime() async {
        let server = makeServer(), state = makeState(followLimit: .zero, server)
        state.show(.overview)
        await state.waitUntilRead()
        #expect(server.askedViews == ["daily_revenue"] && state.source(ofColumn: "day") == "open_orders.placed_at")
        #expect(state.sourceNotes.map(\.text) == [Self.notFollowed] && !state.isReading)
    }

    /// The rest of the page is read and shown.
    @Test func aFailureHidesTheSourcesAlone() async {
        let server = makeServer(), state = makeState(server)
        server.fail(.sources, with: Self.refused)
        state.show(.overview)
        await state.waitUntilRead()
        #expect(server.asked == [.detail, .stats, .rules, .sources])
        #expect(state.hasContent && state.failure == nil && state.obstacle == nil && state.stats.value != nil && state.rules.value != nil)
        #expect(state.source(ofColumn: "day") == nil && state.sourceNotes == [ViewColumnText.notRead("no answer")])
    }

    @Test func aRefusedRightIsTheReason() async {
        let reasons: [(String?, String)] = [
            (nil, "The account may not read the view or a table behind it."), ("SHOW VIEW", "The account lacks the right SHOW VIEW."),
        ]
        for (right, reason) in reasons {
            let server = ObjectServer(), state = makeState(driver: .mysql, server)
            server.change { $0.sources = ["daily_revenue": ViewColumns(gap: .missingRight(right))] }
            state.show(.overview)
            await state.waitUntilRead()
            #expect(state.hasContent && state.failure == nil && state.source(ofColumn: "day") == nil)
            #expect(state.sourceNotes == [.init(mark: .notChecked, text: "Sources of the columns not checked: " + reason)])
        }
    }

    @Test func aMissingConnectionIsTheReason() async {
        let server = makeServer(), state = makeState(driver: .mysql, server)
        server.fail(.sources, with: ObjectReader.Refusal.noConnectionOfItsOwn)
        state.show(.overview)
        await state.waitUntilRead()
        #expect(state.sourceNotes == [ViewColumnText.notRead("BerryDB could not open a second connection.")] && state.waiting == nil)
    }

    /// The sources of the page's own view stay, with the reason for the rest.
    @Test func viewsBehindNeedAConnectionToo() async {
        let server = makeServer(), state = makeState(server)
        server.fail(.sourcesBehind, with: ObjectReader.Refusal.noConnectionOfItsOwn)
        state.show(.overview)
        await state.waitUntilRead()
        #expect(state.source(ofColumn: "day") == "open_orders.placed_at" && !state.isReading)
        #expect(state.sourceNotes.map(\.text) == ["What is behind open_orders was not checked: BerryDB could not open a second connection."])
    }

    /// Their notes and second lines take room above the column that a page was
    /// opened for.
    @Test func aColumnIsNotAtItsPlaceBeforeTheSourcesAreThere() async throws {
        let server = makeServer(), state = makeState(server)
        server.ignore([.sources])
        state.seek(column: "status")
        state.show(.overview)
        try await waitUntilHeld(server)
        #expect(server.asked.last == .sources && state.columnGoal?.isSettled == false)
        server.answer()
        await state.waitUntilRead()
        #expect(state.columnGoal?.isSettled == true)
    }

    /// Neither an answer nor a failure that comes later changes the page.
    @Test(arguments: [ObjectServer.Question.sources, .sourcesBehind], [false, true])
    func aClosedPageEndsTheQuestion(_ question: ObjectServer.Question, fails: Bool) async throws {
        let server = makeServer(), state = makeState(server)
        server.ignore([question])
        if fails { server.fail(question, with: Self.refused) }
        state.show(.overview)
        // Closing takes the reading out of the state, so what waits for its
        // end has to begin before.
        let reading = Task { () -> Bool in
            let isFound = state.isReading
            await state.waitUntilRead()
            return isFound
        }
        try await waitUntilHeld(server)
        #expect(state.isReading && state.detail.value != nil)
        let known = state.sources.value
        state.close()
        #expect(!state.isReading)
        server.answer()
        let isFound = await reading.value
        #expect(isFound && server.asked.last == question)
        #expect(state.sources.value == known && state.sources.failure == nil && !state.isReading)
    }

    /// The person ended the wait, so nothing more is asked.
    @Test(arguments: [ObjectServer.Question.stats, .rules, .sources])
    func aStoppedWaitEndsTheReading(at question: ObjectServer.Question) async {
        let server = makeServer(), state = makeState(server)
        server.fail(question, with: ObjectReader.Refusal.waitWasStopped)
        state.show(.overview)
        await state.waitUntilRead()
        #expect(server.asked.last == question && !state.isReading)
        #expect(state.sourceNotes == [ViewColumnText.notRead(QueryFailure(DriverError.cancelled).message)])
    }

    @Test func anEngineThatIsNotKnownSaysNothing() async {
        let server = ObjectServer(), state = makeState(server)
        state.show(.overview)
        await state.waitUntilRead()
        #expect(state.sourceNotes.isEmpty && state.source(ofColumn: "day") == nil && !state.isReading && !state.showsSources)
    }

    /// The column would be empty on every page.
    @Test func anEngineThatNeverTellsHasNoPlaceForThem() async {
        let server = ObjectServer(), state = makeState(driver: .libsql, server)
        server.change { $0.sources = ["daily_revenue": ViewColumns(gap: .notGiven)] }
        state.show(.overview)
        await state.waitUntilRead()
        #expect(!state.showsSources)
        #expect(state.sourceNotes == [ViewColumnText.notRead("The server does not tell where a column comes from.")])
    }

    // MARK: Reading again

    /// `day` is made from another column now.
    private func changeTheView(_ server: ObjectServer) {
        server.change {
            $0.detail = ObjectSamples.detail("daily_revenue", [ObjectSamples.column("day", "date"), ObjectSamples.column("count", "bigint")])
            $0.sources?["daily_revenue"] = ViewColumns(placed: [("day", Self.step(Self.table("orders"), "paid_at")), ("count", .noSingleColumn)])
        }
    }

    @Test func oldSourcesDoNotStandBesideNewColumns() async throws {
        let server = makeServer(), state = makeState(server)
        state.show(.overview)
        await state.waitUntilRead()
        changeTheView(server)
        server.ignore([.sources])
        state.read()
        try await waitUntilHeld(server)
        #expect(state.detail.value?.columns.map(\.name) == ["day", "count"])
        #expect(state.source(ofColumn: "day") == nil && state.sourceTable(ofColumn: "day") == nil && state.showsSources)
        server.answer()
        await state.waitUntilRead()
        #expect(state.source(ofColumn: "day") == "orders.paid_at")
    }

    /// The notes stay beside the columns that they are about. Beside the new
    /// ones their place is kept and they are not shown.
    @Test(arguments: [false, true])
    func theListDoesNotMoveWhileTheSourcesAreReadAgain(isProduction: Bool) async throws {
        let server = makeServer(), state = makeState(isProduction: isProduction, followLimit: .zero, server)
        state.show(.overview)
        await state.waitUntilRead()
        let notes = state.sourceNotes
        #expect(notes.map(\.text) == [isProduction ? Self.notFollowedOnProduction : Self.notFollowed] && state.notesInPlace.isEmpty)

        server.ignore([.detail])
        state.read()
        try await waitUntilHeld(server)
        #expect(state.isReading && state.sourceNotes == notes && state.notesInPlace.isEmpty)
        // Another click begins again while the old columns are still there.
        state.read()
        #expect(state.sourceNotes == notes && state.notesInPlace.isEmpty)
        server.answer()
        await state.waitUntilRead()

        server.ignore([.sources])
        state.read()
        try await waitUntilHeld(server)
        #expect(state.sourceNotes.isEmpty && state.notesInPlace == notes)
        state.read()
        #expect(state.sourceNotes.isEmpty && state.notesInPlace == notes)
        server.answer()
        await state.waitUntilRead()
        #expect(state.sourceNotes == notes && state.notesInPlace.isEmpty)
    }

    @Test func theLineOfAFailedViewStaysUntilTheNewColumnsAreThere() async throws {
        let server = makeServer(), state = makeState(server)
        server.fail(.sourcesBehind, with: Self.refused)
        state.show(.overview)
        await state.waitUntilRead()
        let notes = state.sourceNotes
        #expect(notes.map(\.text) == ["What is behind open_orders was not checked: no answer"])
        server.fail(.sourcesBehind, with: nil)
        server.ignore([.detail])
        state.read()
        try await waitUntilHeld(server)
        #expect(state.sourceNotes == notes && state.notesInPlace.isEmpty)
        server.answer()
        await state.waitUntilRead()
        #expect(state.sourceNotes.isEmpty && state.notesInPlace.isEmpty)
    }

    /// While the views behind are asked, the first sources have no note yet.
    @Test func thePlaceIsKeptUntilTheLastAnswer() async throws {
        let server = makeServer(), state = makeState(server)
        server.fail(.sourcesBehind, with: Self.refused)
        state.show(.overview)
        await state.waitUntilRead()
        let notes = state.sourceNotes
        server.ignore([.sourcesBehind])
        state.read()
        try await waitUntilHeld(server)
        #expect(state.source(ofColumn: "day") == "open_orders.placed_at" && state.sourceNotes.isEmpty)
        #expect(!notes.isEmpty && state.notesInPlace == notes)
        server.answer()
        await state.waitUntilRead()
        #expect(state.sourceNotes == notes && state.notesInPlace.isEmpty)
    }

    /// A transaction was opened after the columns were read.
    @Test func sourcesThatWaitAreNotTheOldOnes() async {
        let server = makeServer(), state = makeState(server)
        state.show(.overview)
        await state.waitUntilRead()
        changeTheView(server)
        server.fail(.sources, with: ObjectReader.Refusal.transactionIsOpen)
        state.read()
        await state.waitUntilRead()
        #expect(state.source(ofColumn: "day") == nil && state.waiting == .noConnection && !state.isReading)
        #expect(state.sourceNotes == [ViewColumnText.notRead(ObjectText.reason(for: .noConnection, keepsContent: false))])
    }

    // MARK: Production

    /// Opening the page asks for its view. Nobody asked for another one.
    @Test func onProductionOtherViewsAreNotAsked() async {
        let server = makeServer(), state = makeState(isProduction: true, server)
        #expect(server.asked.isEmpty)
        state.show(.overview)
        await state.waitUntilRead()
        #expect(server.askedViews == ["daily_revenue"] && state.source(ofColumn: "day") == "open_orders.placed_at")
        #expect(state.sourceNotes.map(\.text) == [Self.notFollowedOnProduction] && !state.offersSources)
    }

    /// The table is in another database than the listed ones, so nothing
    /// would have been asked without the label either.
    @Test func theLabelIsNoReasonWhereNoViewIsLeft() async {
        let server = ObjectServer(), state = makeState(isProduction: true, server)
        server.change {
            $0.sources = ["daily_revenue": ViewColumns(placed: [("day", Self.step(Self.table("customers", in: "crm"), "since"))])]
            $0.listed = ObjectSamples.listed
        }
        state.show(.overview)
        await state.waitUntilRead()
        #expect(state.source(ofColumn: "day") == "crm.customers.since" && state.sourceNotes.map(\.text) == [Self.notFollowed])
    }

    /// The answer that was on its way is used, and no other view is asked.
    @Test func aLabelThatIsSetMeanwhileEndsTheQuestions() async throws {
        let server = makeServerWithTwoViewsBehind(), state = makeState(server)
        server.ignore([.sourcesBehind])
        state.show(.overview)
        try await waitUntilHeld(server)
        server.change { $0.isProduction = true }
        server.answer()
        await state.waitUntilRead()
        #expect(server.askedViews == ["daily_revenue", "open_orders"])
        #expect(state.source(ofColumn: "day") == "orders.placed_at through open_orders" && state.source(ofColumn: "total") == "totals.sum")
        #expect(state.sourceNotes.map(\.text) == [Self.notFollowedOnProduction])
    }

    @Test func onProductionAnOpenPageDoesNotAskAgainByItself() async {
        for isProduction in [true, false] {
            let server = makeServer(), state = makeState(isProduction: isProduction, server)
            func questions() -> Int { server.asked.filter { $0 == .sources }.count }
            state.show(.overview)
            await state.waitUntilRead()
            state.schemaWasListed(.listed)
            state.readIfNeeded()
            await state.waitUntilRead()
            #expect(server.asked.filter { $0 == .detail }.count == 2)
            #expect(questions() == (isProduction ? 1 : 2) && state.offersSources == isProduction)
            guard isProduction else { continue }
            #expect(state.source(ofColumn: "day") == nil && state.sourceNotes.isEmpty && state.showsSources)
            state.read()
            await state.waitUntilRead()
            #expect(questions() == 2 && !state.offersSources && state.source(ofColumn: "day") == "open_orders.placed_at")
        }
    }

    /// The first question was not sent, so opening the page still asks once.
    @Test func onProductionAQuestionThatWasNotSentIsAskedLater() async {
        let server = makeServer(), state = makeState(isProduction: true, server)
        server.fail(.sources, with: ObjectReader.Refusal.transactionIsOpen)
        state.show(.overview)
        await state.waitUntilRead()
        server.fail(.sources, with: nil)
        state.readIfNeeded()
        await state.waitUntilRead()
        #expect(state.source(ofColumn: "day") == "open_orders.placed_at" && !state.offersSources)
    }

    /// The page was opened at the definition, so the sources come with the
    /// first look at the columns.
    @Test func onProductionTheFirstLookAtTheColumnsAsks() async {
        let server = makeServer(), state = makeState(at: .definition, isProduction: true, server)
        state.show(.definition)
        await state.waitUntilRead()
        #expect(server.askedViews.isEmpty)
        state.section = .overview
        await state.waitUntilRead()
        #expect(server.askedViews == ["daily_revenue"] && !state.offersSources)
    }

    // MARK: Words

    @Test func aTableElsewhereIsNamedWithItsPlace() {
        let columns = ViewColumns(placed: [
            ("a", Self.step(Self.table("orders"), "id")), ("b", Self.step(Self.table("jobs", in: "ops"), "id")),
            ("c", Self.step(Self.table("jobs", in: "dbo", catalog: "msdb"), "id")),
        ])
        let sources = Self.sources(columns)
        let words = ["a", "b", "c"].map { ViewColumnText.source(of: $0, in: sources, besides: Self.object) }
        #expect(words == ["orders.id", "ops.jobs.id", "msdb.dbo.jobs.id"])
    }

    @Test func aColumnThatIsNotKnownHasItsReason() {
        let sources = Self.sources(ViewColumns(placed: [("a", Self.step(Self.table("orders"), "id")), ("b", .notKnown(.columnsNotResolved))]))
        #expect(ViewColumnText.source(of: "b", in: sources, besides: Self.object) == "Not checked")
        let reason = "It is not certain which table the column comes from."
        #expect(ViewColumnText.notes(on: sources, .sqlite, besides: Self.object).map(\.text) == ["Sources of some columns not checked: " + reason])
    }

    /// Only a view that nobody asked was not followed.
    @Test func aPathThatStopsEarlySaysWhy() {
        let direct = ViewColumns(placed: [("a", Self.step(Self.table("open_orders"), "id"))])
        let unread = Self.sources(direct)
        #expect(ViewColumnText.source(of: "a", in: unread, besides: Self.object) == "open_orders.id")
        #expect(ViewColumnText.notes(on: unread, .mysql, besides: Self.object).map(\.text) == [Self.notFollowed])
        #expect(ViewColumnText.notes(on: unread, .mysql, besides: Self.object, isComplete: false).isEmpty)
        for gap in [RoutineGap.missingRight(nil), .locked, .columnsNotResolved] {
            let sources = Self.sources(direct, [Self.table("open_orders"): ViewColumns(gap: gap)])
            let notes = ViewColumnText.notes(on: sources, .mysql, besides: Self.object)
            #expect(notes.map(\.text) == ["What is behind open_orders was not checked: " + ViewColumnText.reason(gap, on: .mysql)], "\(gap)")
        }
    }

    /// The reason of a view further down is not one of the page's view, and
    /// two views with one reason are two lines. Two columns of one view are
    /// one line.
    @Test func aReasonNamesItsView() {
        let direct = ViewColumns(placed: [
            ("a", Self.step(Self.table("v1"), "id")), ("b", Self.step(Self.table("v1"), "total")),
            ("c", Self.step(Self.table("v2", in: "ops"), "id")), ("d", .notKnown(.columnsNotResolved)),
        ])
        let refused = ViewColumns(gap: .missingRight(nil))
        let sources = Self.sources(direct, [Self.table("v1"): refused, Self.table("v2", in: "ops"): refused])
        let reason = "The account may not read the view or a table behind it."
        #expect(ViewColumnText.notes(on: sources, .mysql, besides: Self.object).map(\.text) == [
            "Sources of some columns not checked: It is not certain which table the column comes from.",
            "What is behind ops.v2 was not checked: " + reason, "What is behind v1 was not checked: " + reason,
        ])
    }

    @Test func whatWasFoundInTheTextSaysWhat() {
        let sources = Self.sources(ViewColumns(placed: [("a", .noSingleColumn)], isFoundInText: true))
        let notes = ViewColumnText.notes(on: sources, .sqlite, besides: Self.object)
        #expect(notes == [.init(mark: .estimated, text: "The view combines several queries, as its text shows.")])
    }

    /// Each has words of its own, by what the engine can tell.
    @Test func eachReasonIsSaid() {
        let gaps: [RoutineGap] = [.missingRight(nil), .notGiven, .columnsNotResolved, .notSupported, .locked, .failed(code: "208")]
        for driver in [DriverID.postgres, .mysql, .sqlserver, .sqlite, .libsql] {
            #expect(Set(gaps.map { ViewColumnText.reason($0, on: driver) }).count == gaps.count, "\(driver)")
        }
        #expect(ViewColumnText.reason(.notGiven, on: .libsql) == "The server does not tell where a column comes from.")
        #expect(ViewColumnText.reason(.notGiven, on: .mysql) == "The database did not give it.")
        #expect(ViewColumnText.reason(.missingRight(nil), on: .postgres) == RoutineWords.reason(.missingRight(nil)))
    }

    // MARK: On a connection

    /// SQLite looks through the view between by itself.
    @Test func aFileNamesTheTableBehindAllViews() async throws {
        let setup = [
            "CREATE TABLE orders (id INTEGER PRIMARY KEY, total INT)", "CREATE VIEW open_orders AS SELECT id, total AS amount FROM orders",
            "CREATE VIEW daily AS SELECT amount AS paid, amount * 2 AS twice FROM open_orders",
        ]
        try await SQLiteGridFixture.with(setup, namesFile: true) { fixture in
            let session = fixture.session, connections = ObjectConnections(readLimit: .seconds(600))
            let daily = SchemaObject(kind: .view, name: "daily")
            let names = [daily, SchemaObject(kind: .view, name: "open_orders"), SchemaObject(kind: .table, name: "orders")]
            let reader = ObjectReader(
                session: session, catalog: SchemaCatalog(session: session), connections: connections, names: { names }, isTransactionOpen: { false }
            )
            let found = try await reader.sources(daily, false, .inTransaction), kinds = await reader.listed(daily)
            await connections.closeAll()
            #expect(kinds == [TableRef(name: "daily"): .view, TableRef(name: "open_orders"): .view, TableRef(name: "orders"): .table])
            let columns = try #require(found)
            let paths = ViewColumnPaths(of: TableRef(name: "daily"), columns, kinds: kinds), sources = ObjectSources(paths)
            #expect(paths.next == nil && ViewColumnText.notes(on: sources, .sqlite, besides: daily).isEmpty)
            #expect(ViewColumnText.source(of: "paid", in: sources, besides: daily) == "orders.total")
            #expect(ViewColumnText.source(of: "twice", in: sources, besides: daily) == "Computed, or from several columns")
        }
    }

    /// To prepare the text of a view waits for the locks on its tables, and
    /// only the other connection gives up on one.
    @Test(arguments: [ObjectReader.Access.apart, .inTransaction])
    func mysqlIsAskedOnTheOtherConnectionOnly(_ access: ObjectReader.Access) async throws {
        let server = ViewServer(driver: .mysql), view = SchemaObject(kind: .view, name: "v", database: "shop")
        let connections = ObjectConnections(reads: MetadataConnections(driverType: { _ in ViewServerDriver.self }), readLimit: .seconds(600))
        let reader = server.reader(connections, isTransactionOpen: access == .inTransaction)
        for isBehind in [false, true] { #expect(try await reader.sources(view, isBehind, access) == ViewServer.columns) }
        await connections.closeAll()
        #expect(server.heardFromPerson.isEmpty)
        #expect(server.heardFromApp.filter { $0 == "describe v" }.count == 2)
        let limit = try #require(server.heardFromApp.firstIndex(of: "SET SESSION lock_wait_timeout = 5"))
        let question = try #require(server.heardFromApp.firstIndex(of: "describe v"))
        #expect(limit < question)
    }

    @Test func withoutAnotherConnectionMySQLIsNotAsked() async throws {
        let server = ViewServer(driver: .mysql), view = SchemaObject(kind: .view, name: "v", database: "shop")
        let connections = ObjectConnections(reads: MetadataConnections(driverType: { _ in nil }), readLimit: .seconds(600))
        for access in [ObjectReader.Access.apart, .inTransaction] {
            let reader = server.reader(connections, isTransactionOpen: access == .inTransaction)
            await #expect(throws: ObjectReader.Refusal.noConnectionOfItsOwn) { _ = try await reader.sources(view, false, access) }
        }
        await connections.closeAll()
        #expect(server.heardFromPerson.isEmpty)
    }

    /// On the other engines the view of the page can be asked there, and those
    /// behind it cannot.
    @Test func viewsBehindAreNeverAskedOnThePersonsConnection() async throws {
        let server = ViewServer(driver: .postgres), view = SchemaObject(kind: .view, name: "v", database: "shop")
        let none = ObjectConnections(reads: MetadataConnections(driverType: { _ in nil }), readLimit: .seconds(600))
        for (access, refusal) in [(ObjectReader.Access.apart, ObjectReader.Refusal.noConnectionOfItsOwn), (.inTransaction, .transactionIsOpen)] {
            let reader = server.reader(none, isTransactionOpen: access == .inTransaction)
            await #expect(throws: refusal) { _ = try await reader.sources(view, true, access) }
        }
        await none.closeAll()
        #expect(server.heardFromPerson.isEmpty)
    }
}

/// A server in memory that notes on which connection it is asked about a view.
private final class ViewServer: Sendable {
    static let columns = ViewColumns(placed: [("x", .noSingleColumn)])

    private struct State {
        var person: [String] = []
        var app: [String] = []
    }

    private static let servers = Mutex<[String: ViewServer]>([:])

    private let driver: DriverID
    private let name = "views-\(UUID().uuidString)"
    private let state = Mutex(State())

    init(driver: DriverID) {
        self.driver = driver
        Self.servers.withLock { $0[name] = self }
    }

    static func named(_ name: String) -> ViewServer? { servers.withLock { $0[name] } }

    var heardFromPerson: [String] { state.withLock { $0.person } }
    var heardFromApp: [String] { state.withLock { $0.app } }

    func note(_ text: String, isPerson: Bool) {
        state.withLock { if isPerson { $0.person.append(text) } else { $0.app.append(text) } }
    }

    func reader(_ connections: ObjectConnections, isTransactionOpen: Bool) -> ObjectReader {
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: driver, name: name, database: "shop"),
            connection: ViewServerConnection(server: self, isPerson: true), capabilities: MySQLDriver.capabilities, dialect: MySQLDialect(),
            driverDisplayName: "Views", tunnel: nil, recordHistory: false
        )
        return ObjectReader(
            session: session, catalog: SchemaCatalog(session: session), connections: connections, isTransactionOpen: { isTransactionOpen }
        )
    }
}

private struct ViewServerDriver: DatabaseDriver {
    static let id = MySQLDriver.id
    static let displayName = "Views"
    static let capabilities = MySQLDriver.capabilities
    static let dialect = MySQLDriver.dialect

    func connect(_ config: ConnectionConfig) async throws -> any DriverConnection {
        guard let server = ViewServer.named(config.name) else { throw DriverError.notConnected }
        return ViewServerConnection(server: server, isPerson: false)
    }
}

private actor ViewServerConnection: DriverConnection {
    nonisolated let id = UUID()
    nonisolated let server: ViewServer
    nonisolated let isPerson: Bool

    init(server: ViewServer, isPerson: Bool) {
        self.server = server
        self.isPerson = isPerson
    }

    nonisolated func execute(_ sql: String) -> AsyncThrowingStream<ResultEvent, Error> {
        server.note(sql, isPerson: isPerson)
        return AsyncThrowingStream { continuation in
            continuation.yield(.complete(QueryStats(rowsAffected: 0, duration: .zero)))
            continuation.finish()
        }
    }

    nonisolated func cancelCurrentQuery() {}
    nonisolated var introspector: any Introspector { ViewServerIntrospector(connection: self) }
    func setDatabase(_ name: String) {}
    func ping() -> Bool { true }
    func close() {}
}

private struct ViewServerIntrospector: ViewColumnReading {
    let connection: ViewServerConnection

    func columns(ofView view: TableRef) async throws -> ViewColumns {
        connection.server.note("describe " + view.name, isPerson: connection.isPerson)
        return ViewServer.columns
    }

    func databases() async throws -> [DatabaseInfo] { [] }
    func objects(in database: String?) async throws -> [SchemaObject] { [] }
    func tableDetail(_ ref: TableRef) async throws -> TableDetail { TableDetail(ref: ref, columns: [], indexes: [], foreignKeys: []) }
    func tableStats(_ ref: TableRef) async throws -> TableStats { TableStats(estimatedRowCount: nil, sizeBytes: nil, engine: nil, comment: nil) }
    func ddl(of object: SchemaObject) async throws -> String { "" }
}
