import AppKit
import BerryDataSourceKit
import BerryDriverKit
import Foundation
import SwiftUI
import Testing

@testable import BerryUI

/// A document store that hands out the documents a test makes for a request,
/// page by page, and records what it was asked for.
actor PagedDocumentConnection: DataSourceConnection, DocumentPaging {
    typealias Answer = @Sendable (DocumentPageRequest) throws -> [BerryDocument]

    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var pages: [DocumentPageRequest] = []
        private var queries: [DataSourceQuery] = []
        private var answer: Answer
        /// A page that is asked for and never answered.
        private var hangs = false
        /// How often the tokens that were handed out have expired.
        private var expirations = 0

        init(_ answer: @escaping Answer) { self.answer = answer }

        var requests: [DocumentPageRequest] { lock.withLock { pages } }
        var others: [DataSourceQuery] { lock.withLock { queries } }
        func add(_ request: DocumentPageRequest) -> (answer: Answer, hangs: Bool) {
            lock.withLock {
                pages.append(request)
                return (answer, hangs)
            }
        }
        var current: Answer { lock.withLock { answer } }
        func add(_ query: DataSourceQuery) { lock.withLock { queries.append(query) } }
        var token: String { lock.withLock { "next \(expirations)" } }
        func expireTokens() { lock.withLock { expirations += 1 } }
        func set(hangs: Bool) { lock.withLock { self.hangs = hangs } }
        func set(_ answer: @escaping Answer) { lock.withLock { self.answer = answer } }
    }

    private struct NoIntrospector: DataSourceIntrospector {
        func collections() async throws -> [CollectionRef] { [] }
        func inferredSchema(of collection: CollectionRef, sampleSize: Int) async throws -> [String: String] { [:] }
    }

    nonisolated let id = UUID()
    private nonisolated let log: Log
    private let count: Int64?
    private let collates: Bool

    init(count: Int64? = nil, collates: Bool = true, _ answer: @escaping Answer) {
        self.count = count
        self.collates = collates
        log = Log(answer)
    }

    nonisolated var requests: [DocumentPageRequest] { log.requests }
    nonisolated var queries: [DataSourceQuery] { log.others }
    nonisolated func expireTokens() { log.expireTokens() }
    nonisolated func hang(_ hangs: Bool) { log.set(hangs: hangs) }
    nonisolated func answer(_ answer: @escaping Answer) { log.set(answer) }

    nonisolated func page(_ request: DocumentPageRequest) -> AsyncThrowingStream<DataSourceEvent, Error> {
        let (answer, hangs) = log.add(request)
        return AsyncThrowingStream { continuation in
            if hangs { return }
            do {
                let all = try answer(request)
                let page = Array(all.dropFirst(request.skip).prefix(request.size))
                let end = request.skip + page.count
                if !page.isEmpty { continuation.yield(.items(page)) }
                continuation.yield(.complete(DataSourceStats(
                    itemsReturned: page.count, duration: .milliseconds(3), nextPageToken: end < all.count ? String(end) : nil
                )))
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
    }

    func estimatedCount(of collection: String) async -> Int64? { count }
    func hasOwnCollation(_ collection: String) async -> Bool { collates }

    /// Two pages of one document, for the stores that hand out a token. A
    /// read by the `_id` finds the document among those of the pages.
    nonisolated func query(_ request: DataSourceQuery) -> AsyncThrowingStream<DataSourceEvent, Error> {
        log.add(request)
        if case .mongoFind(_, let filter, _, _) = request { return find(filter["_id"]) }
        var token: String?
        switch request {
        case .qdrantScroll(_, _, let next, _): token = next
        case .esScroll(_, _, let next, _): token = next
        default: break
        }
        let isFirst = token == nil, next = log.token
        return AsyncThrowingStream { continuation in
            guard isFirst || token == next else { return continuation.finish(throwing: DataSourceError.expiredPage) }
            continuation.yield(.items([.object([("id", .int(isFirst ? 1 : 2))])]))
            continuation.yield(.complete(DataSourceStats(
                itemsReturned: 1, duration: .zero, nextPageToken: isFirst ? next : nil
            )))
            continuation.finish()
        }
    }

    private nonisolated func find(_ id: BerryDocument?) -> AsyncThrowingStream<DataSourceEvent, Error> {
        let all = try? log.current(DocumentPageRequest(collection: "", filter: .object([]), size: 0))
        let found = (all ?? []).filter { $0["_id"] == id }
        return AsyncThrowingStream { continuation in
            if !found.isEmpty { continuation.yield(.items(found)) }
            continuation.finish()
        }
    }

    func listCollections() async throws -> [CollectionRef] { [] }
    func createCollection(_ ref: CollectionRef, options: BerryDocument) async throws {}
    func write(_ change: DataSourceChangeSet) async throws -> DataSourceWriteResult { DataSourceWriteResult(affectedCount: 1) }
    nonisolated func cancelCurrentQuery() {}
    nonisolated var introspector: any DataSourceIntrospector { NoIntrospector() }
    func ping() async -> Bool { true }
    func close() async {}
}

@MainActor
@Suite("Pages of a collection")
struct CollectionPagesTests {
    private nonisolated static func documents(_ count: Int) -> [BerryDocument] {
        (0..<count).map { number in
            .object([
                ("_id", .int(Int64(number))), ("name", .string("user \(number)")),
                ("address", .object([("city", .string("Huế")), ("zip", .null)])),
            ])
        }
    }

    private func tab(
        _ connection: PagedDocumentConnection, kind: DataSourceKind = .document, stopRead: CollectionTabState.StopRead? = nil
    ) -> CollectionTabState {
        CollectionTabState(ref: CollectionRef(name: "users"), kind: kind, connection: connection, stopRead: stopRead)
    }

    private func ids(_ state: CollectionTabState) -> [Int64] { state.buffer.items.compactMap { $0["_id"]?.integer } }

    private static let written = DataSourceBatchOutcome(succeeded: 1, affected: 1, outcome: .succeeded)

    @Test func everyPageTogetherHoldsEachDocumentOnce() async {
        let connection = PagedDocumentConnection { _ in Self.documents(1_200) }
        let state = tab(connection)
        state.run()
        await state.buffer.waitUntilFinished()
        #expect(state.buffer.itemCount == 500 && state.hasMore)
        state.loadMore()
        // A second click while the page is on its way asks for nothing.
        state.loadMore()
        await state.buffer.waitUntilFinished()
        state.loadMore()
        await state.buffer.waitUntilFinished()
        #expect(ids(state) == (0..<1_200).map { Int64($0) })
        #expect(!state.hasMore)
        state.loadMore()
        #expect(connection.requests.map(\.skip) == [0, 500, 1_000])
    }

    @Test func aFilterThatCannotBeReadIsNotSent() async {
        let connection = PagedDocumentConnection { _ in Self.documents(3) }
        let state = tab(connection)
        state.run()
        await state.buffer.waitUntilFinished()
        state.filterText = "{ name: }"
        state.run()
        #expect(state.filterProblem?.rest == "}")
        #expect(ids(state) == [0, 1, 2] && connection.requests.count == 1)

        state.filterText = #"{ $where: "true" }"#
        #expect(state.filterProblem == nil)
        state.run()
        #expect(state.filterProblem?.message.contains("$where") == true)
        #expect(connection.requests.count == 1)
    }

    @Test func aFilterTheServerRefusesLeavesTheDocuments() async {
        let connection = PagedDocumentConnection { request in
            if request.filter["name"] != nil { throw DataSourceError.queryFailed("unknown operator: $foo") }
            return Self.documents(3)
        }
        let state = tab(connection)
        state.run()
        await state.buffer.waitUntilFinished()
        state.filterText = "{ name: { $foo: 1 } }"
        state.run()
        await state.buffer.waitUntilFinished()
        #expect(state.filterProblem?.message.contains("unknown operator: $foo") == true)
        #expect(state.buffer.page == .none && state.shown.filter == nil && ids(state) == [0, 1, 2])
    }

    @Test func aLostConnectionLeavesTheDocumentsAndThePageCanBeAskedForAgain() async {
        let connection = PagedDocumentConnection { _ in Self.documents(700) }
        let state = tab(connection)
        state.run()
        await state.buffer.waitUntilFinished()
        connection.answer { _ in throw DataSourceError.connectionLost("reset") }
        state.loadMore()
        await state.buffer.waitUntilFinished()
        guard case .failed(let failure, isNext: true) = state.buffer.page else {
            Issue.record("the page did not fail")
            return
        }
        #expect(failure.isConnectionLost && state.buffer.itemCount == 500)

        connection.answer { _ in Self.documents(700) }
        state.retryPage()
        await state.buffer.waitUntilFinished()
        #expect(ids(state) == (0..<700).map { Int64($0) })
    }

    /// The tab is still there when the session has another connection.
    @Test func theNextPageComesFromTheConnectionThatReplacedALostOne() async throws {
        let first = PagedDocumentConnection { _ in Self.documents(700) }
        let second = PagedDocumentConnection { _ in Self.documents(700) }
        let session = DataSourceSession(
            profileID: nil, connection: first, kind: .document, capabilities: DataSourceCapabilities(write: true),
            driverDisplayName: "MongoDB", displayName: "shop", openAnother: { second }
        )
        let state = CollectionTabState(ref: CollectionRef(name: "users"), session: session)
        state.run()
        await state.buffer.waitUntilFinished()
        session.live.suspend()
        try await session.reopen()
        state.loadMore()
        await state.buffer.waitUntilFinished()
        #expect(ids(state) == (0..<700).map { Int64($0) })
        #expect(first.requests.count == 1 && second.requests.map(\.skip) == [500])
    }

    /// The person would look for a mistake in the filter.
    @Test func aReadCutOffByALossIsNoProblemOfTheFilter() async {
        let connection = PagedDocumentConnection { _ in Self.documents(3) }
        let state = tab(connection)
        state.run()
        await state.buffer.waitUntilFinished()
        connection.answer { _ in throw DriverError.interrupted }
        state.filterText = "{ name: 1 }"
        state.run()
        await state.buffer.waitUntilFinished()
        #expect(state.filterProblem == nil && ids(state) == [0, 1, 2])
        guard case .failed(let failure, isNext: false) = state.buffer.page else {
            Issue.record("the read did not fail")
            return
        }
        #expect(failure.isAboutConnection && !failure.isConnectionLost)
    }

    /// Nor of the statement, when nothing was read before.
    @Test func aFirstReadCutOffByALossIsAboutTheConnection() async throws {
        let connection = PagedDocumentConnection { _ in throw DriverError.interrupted }
        let state = tab(connection)
        state.run()
        await state.buffer.waitUntilFinished()
        let failure = try #require(state.buffer.failure)
        #expect(failure.isAboutConnection && !failure.isConnectionLost)
    }

    @Test func stopLeavesTheDocumentsAndTellsTheServer() async throws {
        let connection = PagedDocumentConnection { _ in Self.documents(700) }
        let (tags, stopped) = AsyncStream<String>.makeStream()
        let state = tab(connection) { stopped.yield($0) }
        state.run()
        await state.buffer.waitUntilFinished()
        connection.hang(true)
        state.loadMore()
        #expect(state.buffer.isReading)
        state.cancel()
        #expect(state.buffer.page == .stopped(isNext: true) && state.buffer.itemCount == 500)
        var iterator = tags.makeAsyncIterator()
        #expect(await iterator.next() == connection.requests.last?.tag)

        connection.hang(false)
        state.retryPage()
        await state.buffer.waitUntilFinished()
        #expect(state.buffer.itemCount == 700)
        // Nothing runs any more.
        state.cancel()
        stopped.finish()
        #expect(await iterator.next() == nil)
    }

    @Test func aWriteKeepsFilterOrderAndPages() async throws {
        let connection = PagedDocumentConnection { _ in Self.documents(900) }
        let state = tab(connection)
        state.filterText = "{ active: true }"
        state.run()
        await state.buffer.waitUntilFinished()
        state.sort(by: DocumentSort(field: "name", ascending: false))
        await state.buffer.waitUntilFinished()
        state.loadMore()
        await state.buffer.waitUntilFinished()
        // Typed and not applied.
        state.filterText = "{ active: "
        let opened = state.buffer.items[0]
        let edited = BerryDocument.object([("_id", .int(0)), ("name", .string("An")), ("address", opened["address"] ?? .null)])
        #expect(try await state.save(edited, opened: opened) { _ in Self.written } == .saved)
        await state.buffer.waitUntilFinished()
        let request = try #require(connection.requests.last)
        #expect(request.filter == .object([("active", .bool(true))]))
        #expect(request.sort == DocumentSort(field: "name", ascending: false))
        #expect(request.skip == 0 && request.size == 900)
        #expect(state.buffer.itemCount == 900 && state.filterText == "{ active: ")
    }

    /// The server can have made the change that it answers with an error to.
    @Test func aWriteThatFailedIsReadAgain() async throws {
        let connection = PagedDocumentConnection { _ in Self.documents(3) }
        let state = tab(connection)
        state.run()
        await state.buffer.waitUntilFinished()
        let opened = state.buffer.items[0]
        let edited = BerryDocument.object([("_id", .int(0)), ("name", .string("An")), ("address", opened["address"] ?? .null)])
        let result = try await state.save(edited, opened: opened) { _ in
            connection.answer { _ in [edited] }
            return DataSourceBatchOutcome(succeeded: 0, outcome: .failed("waiting for replication timed out"))
        }
        #expect(result == .refused("waiting for replication timed out"))
        await state.buffer.waitUntilFinished()
        #expect(state.buffer.items == [edited])
    }

    @Test func aFilterWithoutAMatchIsTakenBack() async {
        let connection = PagedDocumentConnection { request in request.filter == .object([]) ? Self.documents(3) : [] }
        let state = tab(connection)
        state.run()
        await state.buffer.waitUntilFinished()
        state.filterText = "{ name: 'nobody' }"
        state.run()
        await state.buffer.waitUntilFinished()
        #expect(state.buffer.itemCount == 0 && state.buffer.state == .complete && state.shown.filter != nil)
        state.clearFilter()
        await state.buffer.waitUntilFinished()
        #expect(state.buffer.itemCount == 3 && state.shown.filter == nil)
    }

    @Test func aFilterByAValueKeepsItsTypeAndTheFilterBefore() async throws {
        let connection = PagedDocumentConnection { _ in Self.documents(3) }
        let state = tab(connection)
        state.run()
        await state.buffer.waitUntilFinished()
        let id = BerryDocument.objectID("56e1fc72e0c917e9c4714161")
        state.filter(by: ["owner"], id)
        await state.buffer.waitUntilFinished()
        state.filter(by: ["address", "zip"], .null)
        await state.buffer.waitUntilFinished()
        #expect(connection.requests.last?.filter == .object([
            ("owner", id), ("address.zip", .object([("$type", .int(10))])),
        ]))
    }

    /// Only without a filter: the server knows how many documents there are,
    /// not how many match.
    @Test func theNumberOfDocumentsIsAnEstimate() async throws {
        let connection = PagedDocumentConnection(count: 4_200_000) { _ in Self.documents(700) }
        let state = tab(connection)
        state.run()
        await state.buffer.waitUntilFinished()
        // It is asked for after the documents, and nothing tells when it is
        // there. The limit is only for a count that never comes.
        let deadline = ContinuousClock.now + .seconds(240)
        while state.estimatedCount == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(state.estimatedCount == 4_200_000)
        state.filterText = "{ a: 1 }"
        state.run()
        await state.buffer.waitUntilFinished()
        #expect(state.estimatedCount == nil)
    }

    /// Also with a filter and without a next page, unlike the estimate.
    @Test(arguments: [true, false])
    func aTextIsComparedExactlyWhereTheCollectionWouldNot(collates: Bool) async throws {
        let connection = PagedDocumentConnection(collates: collates) { _ in Self.documents(1) }
        let state = tab(connection)
        let opened = Self.documents(1)[0]
        let edited = BerryDocument.object([("_id", .int(0)), ("name", .string("An")), ("address", opened["address"] ?? .null)])
        func asksForCollation() throws -> Bool {
            guard case .updateByFilter(_, _, _, _, let collation)? = try state.edit(edited, of: opened)?.command else { return false }
            return collation != nil
        }
        // Not known yet, so the update asks for it.
        #expect(try asksForCollation())
        state.filterText = "{ a: 1 }"
        state.run()
        await state.buffer.waitUntilFinished()
        let deadline = ContinuousClock.now + .seconds(240)
        while state.hasOwnCollation == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(state.hasOwnCollation == collates)
        #expect(try asksForCollation() == collates)
    }

    /// "ANN" can have taken the place of "ann", and is not the document that
    /// was opened.
    @Test func aDocumentIsReadAgainByExactlyItsID() async throws {
        func document(_ number: Int64) -> BerryDocument { .object([("_id", .string("ann")), ("n", .int(number))]) }
        let connection = PagedDocumentConnection { _ in [] }
        let state = tab(connection)
        _ = try await state.save(document(2), opened: document(1)) { _ in
            DataSourceBatchOutcome(succeeded: 1, affected: 0, outcome: .succeeded)
        }
        let filters = connection.queries.compactMap { query -> String? in
            guard case .mongoFind(_, let filter, _, _) = query else { return nil }
            return ExtendedJSON.text(filter)
        }
        #expect(filters == [#"{"_id":{"$eq":"ann","$regex":"\\Aann\\z"}}"#])
    }

    @Test func theOtherStoresGoOnWithTheirToken() async {
        for kind in [DataSourceKind.vector, .search] {
            let connection = PagedDocumentConnection { _ in [] }
            let state = tab(connection, kind: kind)
            state.run()
            await state.buffer.waitUntilFinished()
            #expect(state.hasMore)
            state.loadMore()
            await state.buffer.waitUntilFinished()
            #expect(state.buffer.items.compactMap { $0["id"]?.integer } == [1, 2] && !state.hasMore)
            #expect(state.sortProblem("name") != nil && state.fixedOrderReason != nil)
        }
    }

    @Test(arguments: [DataSourceKind.vector, .search])
    func aWriteKeepsThePagesOfTheOtherStores(kind: DataSourceKind) async {
        let connection = PagedDocumentConnection { _ in [] }
        let state = tab(connection, kind: kind)
        state.run()
        await state.buffer.waitUntilFinished()
        state.loadMore()
        await state.buffer.waitUntilFinished()
        await state.delete([.object([("id", .int(1)), ("_id", .string("1"))])], askedBy: nil) { _, _ in Self.written }
        await state.buffer.waitUntilFinished()
        #expect(state.buffer.items.compactMap { $0["id"]?.integer } == [1, 2] && !state.hasMore)
        // The point is read once more before it is deleted.
        let reads = kind == .vector ? 5 : 4
        #expect(state.writeError == nil && state.buffer.stats?.itemsReturned == 2 && connection.queries.count == reads)
    }

    /// With the same token the page would fail each time.
    @Test func aPageThatWasAskedForTooLateIsReadFromTheStart() async {
        let connection = PagedDocumentConnection { _ in [] }
        let state = tab(connection, kind: .search)
        state.run()
        await state.buffer.waitUntilFinished()
        connection.expireTokens()
        state.loadMore()
        await state.buffer.waitUntilFinished()
        guard case .failed(_, isNext: true) = state.buffer.page else {
            Issue.record("the page did not fail")
            return
        }
        #expect(state.buffer.itemCount == 1)
        state.retryPage()
        await state.buffer.waitUntilFinished()
        #expect(state.buffer.items.compactMap { $0["id"]?.integer } == [1, 2] && state.buffer.page == .none)
    }

    @Test func aFieldWithADotCannotBeSortedBy() {
        let state = tab(PagedDocumentConnection { _ in [] })
        #expect(state.fixedOrderReason == nil && state.sortProblem("name") == nil)
        #expect(state.sortProblem("a.b") != nil && state.sortProblem("$a") != nil)
    }

    @Test func theQueryTabGetsTheFilterOnScreen() async throws {
        let state = tab(PagedDocumentConnection { _ in Self.documents(1) })
        state.filterText = "{ age: { $gt: 5 } }"
        state.run()
        await state.buffer.waitUntilFinished()
        state.sort(by: DocumentSort(field: "age", ascending: true))
        await state.buffer.waitUntilFinished()
        #expect(state.asQuery() == "db.users.find({ age: { $gt: 5 } }).sort({ age: 1, _id: 1 }).limit(500)")
        state.filterText = #"{ a: { "$symbol": "x" } }"#
        state.run()
        await state.buffer.waitUntilFinished()
        #expect(state.asQuery() == nil && state.filterProblem != nil)
    }

    // MARK: Typing a filter

    @Test func namesAreOfferedWhereANameStands() {
        let names = DocumentFieldNames.names(in: Self.documents(2), kind: .document)
        #expect(names == ["_id", "name", "address", "address.city", "address.zip"])
        func offered(_ text: String) -> [String] { FilterSuggestion.suggestions(for: text, names: names).map(\.text) }
        #expect(offered("{ ci") == [#"{ "address.city": "#])
        #expect(offered("{ a: 1, 'na") == ["{ a: 1, 'name': "])
        #expect(offered("{").count == names.count)
        #expect(offered(#"{ "must": [{ "key": "na"#) == [#"{ "must": [{ "key": "name""#])
        for text in ["", "{ name: na", "{ name: { $in: [1, n", "{ name"] { #expect(offered(text).isEmpty, "\(text)") }
    }

    @Test func theFieldsOfTheOtherStoresHaveNoRoot() {
        let hit = BerryDocument.object([("_id", .string("1")), ("_source", .object([("tags", .array([.object([("n", .int(1))])]))]))])
        #expect(DocumentFieldNames.names(in: [hit], kind: .search) == ["tags", "tags.n"])
        let point = BerryDocument.object([("id", .int(1)), ("payload", .object([("lang", .string("vi"))]))])
        #expect(DocumentFieldNames.names(in: [point], kind: .vector) == ["lang"])
    }

    // MARK: In the grid

    private final class ClickedTable: NSTableView {
        var column = 0
        override var clickedRow: Int { 0 }
        override var clickedColumn: Int { column }
    }

    private func grid(_ state: CollectionTabState) -> (DocumentGridView.Coordinator, ClickedTable) {
        let coordinator = DocumentGridView.Coordinator(), table = ClickedTable()
        table.dataSource = coordinator
        table.delegate = coordinator
        coordinator.tableView = table
        coordinator.parent = DocumentGridView(browsing: state, onViewDocument: { _ in }, onDelete: { _ in })
        coordinator.sync(buffer: state.buffer)
        return (coordinator, table)
    }

    @Test func theMenuFiltersByTheClickedField() async throws {
        let connection = PagedDocumentConnection { _ in Self.documents(3) + [.object([("_id", .int(9)), ("extra", .int(1))])] }
        let state = tab(connection)
        state.run()
        await state.buffer.waitUntilFinished()
        let (coordinator, table) = grid(state), menu = NSMenu()
        #expect(state.buffer.columns == ["_id", "name", "address", "extra"])

        table.column = 3
        coordinator.menuNeedsUpdate(menu)
        menu.performActionForItem(at: 1)
        await state.buffer.waitUntilFinished()
        #expect(connection.requests.last?.filter == .object([("extra", .object([("$exists", .bool(false))]))]))

        state.clearFilter()
        await state.buffer.waitUntilFinished()
        coordinator.sync(buffer: state.buffer)
        table.column = 2
        coordinator.menuNeedsUpdate(menu)
        let fields = try #require(menu.items.compactMap(\.submenu).first)
        #expect(fields.items.map(\.title) == ["city = Huế", "zip = \(BerryDocument.null.gridCellString)"])
        fields.performActionForItem(at: 0)
        await state.buffer.waitUntilFinished()
        #expect(connection.requests.last?.filter == .object([("address.city", .string("Huế"))]))
    }

    @Test func onlyAFieldThatCanBeSortedByHasASortingHeader() async throws {
        let state = tab(PagedDocumentConnection { _ in [.object([("_id", .int(1)), ("a.b", .int(1))])] })
        state.run()
        await state.buffer.waitUntilFinished()
        #expect(grid(state).1.tableColumns.map { $0.sortDescriptorPrototype?.key } == ["_id", nil])
        state.sort(by: DocumentSort(field: "_id", ascending: false))
        await state.buffer.waitUntilFinished()
        #expect(grid(state).1.sortDescriptors.map(\.ascending) == [false])
        let points = tab(PagedDocumentConnection { _ in [] }, kind: .vector)
        points.run()
        await points.buffer.waitUntilFinished()
        #expect(grid(points).1.tableColumns.map { $0.sortDescriptorPrototype?.key } == [nil])
    }

    // MARK: Texts and pictures

    @Test func theStatusBarTellsHowMuchIsThere() throws {
        let english = try ExternalToolFixture.english()
        let vietnamese = try #require(berryModuleBundle.path(forResource: "vi", ofType: "lproj").flatMap(Bundle.init(path:)))
        func text(_ loaded: Int, _ hasMore: Bool, _ total: Int64?, _ bundle: Bundle) -> String {
            CollectionPagingStatus.text(loaded: loaded, hasMore: hasMore, total: total, bundle: bundle)
        }
        #expect(text(500, true, 900, english) == "500 of about 900 loaded")
        #expect(text(500, true, 20, english) == "500 loaded, there are more")
        #expect(text(7, false, 20, english) == "All 7 loaded")
        for (hasMore, total) in [(true, Int64(900)), (true, nil), (false, nil)] as [(Bool, Int64?)] {
            #expect(text(500, hasMore, total, vietnamese) != text(500, hasMore, total, english))
        }
    }

    private func view(_ state: CollectionTabState) -> CollectionTabView {
        CollectionTabView(state: state, session: nil, onWrite: { _, _ in Self.written }, onOpenQuery: { _ in })
    }

    @Test func picturesOfTheTab() async throws {
        let wide = CGSize(width: 900, height: 320), narrow = CGSize(width: 420, height: 320)
        let connection = PagedDocumentConnection(count: 4_200_000) { request in
            request.filter["name"] == .string("nobody") ? [] : Self.documents(1_200)
        }
        let state = tab(connection)
        state.run()
        await state.buffer.waitUntilFinished()
        state.sort(by: DocumentSort(field: "name", ascending: false))
        await state.buffer.waitUntilFinished()
        try await ViewSnapshot.write("collection-pages", size: wide, view(state))
        try await ViewSnapshot.write("collection-pages-narrow", size: narrow, view(state))
        state.filterText = "{ name: { $regex: }"
        state.run()
        try await ViewSnapshot.write("collection-filter-problem", size: narrow, view(state))
        connection.answer { _ in throw DataSourceError.connectionLost("The server closed the connection.") }
        state.loadMore()
        await state.buffer.waitUntilFinished()
        try await ViewSnapshot.write("collection-page-failed", size: wide, view(state))
        connection.answer { _ in [] }
        state.filterText = "{ name: 'nobody' }"
        state.run()
        await state.buffer.waitUntilFinished()
        try await ViewSnapshot.write("collection-no-match", size: wide, view(state))
        let points = tab(PagedDocumentConnection { _ in [] }, kind: .vector)
        points.run()
        await points.buffer.waitUntilFinished()
        try await ViewSnapshot.write("collection-of-points", size: narrow, view(points))
    }
}
