import AppKit
import BerryDataSourceKit
import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore
@testable import BerryUI

/// A store with one collection, which records what reaches it.
private actor PointStore: VectorSearching {
    private struct NoSchema: DataSourceIntrospector {
        func collections() async throws -> [CollectionRef] { [] }
        func inferredSchema(of collection: CollectionRef, sampleSize: Int) async throws -> [String: String] { [:] }
    }

    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var asked: [DataSourceQuery] = []
        var queries: [DataSourceQuery] { lock.withLock { asked } }
        func add(_ query: DataSourceQuery) { lock.withLock { asked.append(query) } }
    }

    nonisolated let id = UUID()
    private nonisolated let log = Log()
    private let fields: [VectorField]
    /// What a read of one point returns, by id.
    private let stored: [PointID: BerryDocument]
    private(set) var writes: [DataSourceChangeSet] = []
    nonisolated var queries: [DataSourceQuery] { log.queries }

    init(fields: [VectorField] = [], points: [PointID: BerryDocument] = [:]) {
        self.fields = fields
        self.stored = points
    }

    func vectorFields(of collection: String) async throws -> [VectorField] { fields }
    func points(_ ids: [PointID], withVectors: Bool, in collection: String) async throws -> [BerryDocument] {
        ids.compactMap { stored[$0] }
    }

    nonisolated func query(_ request: DataSourceQuery) -> AsyncThrowingStream<DataSourceEvent, Error> {
        log.add(request)
        return AsyncThrowingStream {
            $0.yield(.items([.object([("id", .int(1)), ("payload", .object([]))])]))
            $0.yield(.complete(DataSourceStats(itemsReturned: 1, duration: .zero)))
            $0.finish()
        }
    }

    func write(_ change: DataSourceChangeSet) async throws -> DataSourceWriteResult {
        writes.append(change)
        return DataSourceWriteResult(affectedCount: 1)
    }

    func listCollections() async throws -> [CollectionRef] { [CollectionRef(name: "docs")] }
    func createCollection(_ ref: CollectionRef, options: BerryDocument) async throws {}
    nonisolated func cancelCurrentQuery() {}
    nonisolated var introspector: any DataSourceIntrospector { NoSchema() }
    func ping() async -> Bool { true }
    func close() async {}
}

private let title = VectorField(name: "title", kind: .dense, size: 2, distance: "Euclid")
private let words = VectorField(name: "words", kind: .sparse)
private let plain = VectorField(name: nil, kind: .dense, size: 2, distance: "Cosine")

private func search(_ text: String) throws -> VectorQuery? {
    guard case let .search(_, vector, _, _, _) = try QdrantQueryScript.parse(text) else { return nil }
    return vector
}

@Suite("Qdrant query tab")
@MainActor
struct QdrantQueryTabTests {
    private func opened(_ text: String, on store: PointStore) async -> QdrantQueryTabState {
        let tab = QdrantQueryTabState(title: "Q", rawJSON: text)
        await tab.readVectorFields(on: GateTestSessions.dataSource(store, kind: .vector))
        return tab
    }

    /// The tab would otherwise ask to save what nobody typed.
    @Test func theFirstVectorIsChosenWithoutAChange() async throws {
        let store = PointStore(fields: [title, words])
        let tab = await opened(#"{"collection": "docs", "vector": [1, 2]}"#, on: store)
        #expect(tab.vectorName == "title")
        #expect(tab.vectorField == title)
        #expect(!tab.isDirty)
        #expect(try search(tab.formJSON)?.using == "title")
        tab.vectorName = "words"
        #expect(tab.isDirty)
    }

    @Test func aVectorWithoutANameStaysWithoutOne() async throws {
        let tab = await opened(#"{"collection": "docs", "vector": [1, 2]}"#, on: PointStore(fields: [plain, words]))
        #expect(tab.vectorName == nil)
        #expect(tab.vectorField == plain)
        #expect(try search(tab.formJSON) == VectorQuery(.dense([1, 2])))
    }

    @Test func anotherCollectionHasOtherVectors() async {
        let tab = await opened(#"{"collection": "docs", "using": "words", "similar_to": 1}"#, on: PointStore(fields: [title, words]))
        tab.choose(collection: "docs")
        #expect(tab.vectorName == "words")
        tab.choose(collection: "people")
        #expect(tab.vectorName == nil)
        #expect(tab.vectorFields.isEmpty)

        tab.vectorName = "words"
        tab.rawJSON = #"{"collection": "docs"}"#
        tab.syncJSONToForm()
        #expect(tab.collection == "docs")
        #expect(tab.vectorName == nil)
    }

    @Test(arguments: [
        #"{"collection": "docs", "using": "title", "vector": [0.1, 2], "top": 3, "score_threshold": 0.5, "with_vector": true}"#,
        #"{"collection": "docs", "using": "words", "vector": {"indices": [1, 5], "values": [0.3, 0.8]}}"#,
        #"{"collection": "docs", "using": "pages", "vector": [[1, 2], [3, 4]], "filter": {"must": []}}"#,
        #"{"collection": "docs", "similar_to": 18446744073709551615}"#,
        #"{"collection": "docs", "with_vector": true}"#,
    ])
    func theFormKeepsWhatTheTextSays(text: String) throws {
        let tab = QdrantQueryTabState(title: "Q", rawJSON: text)
        #expect(try QdrantQueryScript.parse(tab.formJSON) == QdrantQueryScript.parse(text))
    }

    /// Left out, each of these would run as another query.
    @Test func whatTheFormCannotReadIsNotSent() {
        @MainActor func problem(_ change: @MainActor (QdrantQueryTabState) -> Void) -> String? {
            let store = PointStore()
            let tab = QdrantQueryTabState(title: "Q", collection: "docs")
            change(tab)
            tab.run(session: GateTestSessions.dataSource(store, kind: .vector), applyWrites: { _ in
                DataSourceBatchOutcome(succeeded: 0, outcome: .cancelled)
            })
            #expect(!tab.isRunning)
            #expect(store.queries.isEmpty)
            return tab.failure?.message
        }
        #expect(problem { $0.vectorText = "0.1, 0.2" } == QdrantQueryError.unreadableVector.errorDescription)
        #expect(problem { $0.vectorText = "[1e300]" } == QueryRefusal.numberTooLarge(type: "float32").message)
        #expect(problem { $0.payloadFilterText = "lang = vi" } == QdrantQueryError.unreadableFilter.errorDescription)
        #expect(problem { $0.comparesWithPoint = true } == QdrantQueryError.unreadablePoint.errorDescription)
        let threshold = problem {
            $0.vectorText = "[1]"
            $0.scoreThresholdText = "0,7"
        }
        #expect(threshold == QdrantQueryError.needsNumber("score_threshold").errorDescription)
    }

    @Test func theJSONEditorKnowsTheVectors() async {
        let tab = QdrantQueryTabState(title: "Q", rawJSON: #"{"collection": "docs"}"#)
        tab.mode = .json
        tab.rawJSON = "{\"collection\" : \"people\", \"using\": \""
        #expect(tab.editedCollection == "people")
        await tab.readVectorFields(on: GateTestSessions.dataSource(PointStore(fields: [plain, title, words]), kind: .vector))
        let items = QdrantCompletionProvider.suggestions(
            text: tab.rawJSON, utf16Cursor: (tab.rawJSON as NSString).length, collections: [], vectors: tab.vectorFields
        )
        #expect(items.map(\.insert) == ["title", "words"])
        #expect(tab.vectorName == nil)

        tab.rawJSON = #"{"collection": "people"}"#
        tab.mode = .form
        tab.syncJSONToForm()
        #expect(tab.vectorFields == [plain, title, words])
    }

    @Test func aSmallerDistanceIsNearer() {
        #expect(title.isNearestSmallest)
        #expect(!plain.isNearestSmallest)
        #expect(title.summary.contains("title · ") && title.summary.hasSuffix(" · 2 · Euclid"))
    }
}

@Suite("Points of a Qdrant collection")
@MainActor
struct QdrantPointTests {
    private static let whole = BerryDocument.object([
        ("id", .int(-1)), ("payload", .object([("lang", .string("vi"))])),
        ("vector", .object([
            ("title", .vector([0.1, 2, 3, 4])),
            ("words", .object([("indices", .array([.int(7), .int(4_294_967_295)])), ("values", .vector([0.5, 1]))])),
        ])),
    ])
    /// As the grid has it when the vectors were not asked for.
    private static let bare = BerryDocument.object([("id", .int(-1)), ("payload", .object([("lang", .string("vi"))]))])

    private func collection(_ store: PointStore) -> CollectionTabState {
        CollectionTabState(ref: CollectionRef(name: "docs"), kind: .vector, connection: store)
    }

    private func buffer(_ documents: [BerryDocument]) async -> DataSourceResultBuffer {
        let buffer = DataSourceResultBuffer()
        buffer.consume(AsyncThrowingStream {
            $0.yield(.items(documents))
            $0.finish()
        })
        await buffer.waitUntilFinished()
        return buffer
    }

    private final class ClickedTable: NSTableView {
        var column = -1
        override var clickedRow: Int { 0 }
        override var clickedColumn: Int { column }
    }

    @Test func eachVectorHasAColumnOfItsName() async throws {
        let several = BerryDocument.object([("id", .int(2)), ("vector", .object([("pages", .array([.vector([1, 2]), .vector([3, 4])]))]))])
        let documents = await buffer([Self.whole, Self.bare, several])
        let coordinator = DocumentGridView.Coordinator(), table = NSTableView()
        coordinator.tableView = table
        var grid = DocumentGridView(buffer: documents)
        let pages = VectorField(name: "pages", kind: .multi, size: 2)
        grid.points = PointGrid(fields: [title, words, pages], onFindSimilar: { _, _ in }, onCopyVector: { _, _ in })
        grid.showsPoints = true
        coordinator.parent = grid
        coordinator.sync(buffer: documents)
        #expect(table.tableColumns.map(\.title) == ["id", "payload", "title", "words", "pages"])
        @MainActor func text(_ row: Int, _ column: Int) -> String? {
            let cell = coordinator.tableView(table, viewFor: table.tableColumns[column], row: row) as? NSTextField
            return cell?.stringValue
        }
        #expect(text(0, 0) == "18446744073709551615")
        #expect(text(2, 0) == "2")
        #expect(text(0, 2) == "[0.1, 2, 3, …] (4)")
        #expect(text(0, 3) == "{7: 0.5, 4294967295: 1} (2)")
        #expect(text(0, 4) == "NULL")
        #expect(text(1, 2) == L("not loaded"))
        #expect(text(2, 4) == "2 × [1, 2] (2)")
        #expect(coordinator.tableView(table, viewFor: table.tableColumns[2], row: 1)?.toolTip?.contains(L("Load Vectors")) == true)
        #expect(coordinator.tableView(table, viewFor: table.tableColumns[2], row: 0)?.toolTip == nil)

        grid.points = nil
        coordinator.parent = grid
        coordinator.sync(buffer: documents)
        #expect(table.tableColumns.map(\.title) == ["id", "payload", "vector"])
        #expect(text(0, 0) == "18446744073709551615")

        // Another store can have an `id` that is a negative number.
        grid.showsPoints = false
        coordinator.parent = grid
        coordinator.sync(buffer: documents)
        #expect(text(0, 0) == "-1")
    }

    @Test func theDocumentSheetHasTheIDOfThePoint() throws {
        let shown = DocumentCellViewerSheet.text(of: Self.bare, kind: .vector)
        #expect(shown.contains("18446744073709551615") && !shown.contains("-1"))
        #expect(try DocumentCellViewerSheet.parse(shown, kind: .vector, replacing: Self.bare)["id"] == .int(-1))
        #expect(throws: QdrantQueryError.unreadablePoint) {
            try DocumentCellViewerSheet.parse(#"{"id": -5, "vector": [1]}"#, kind: .vector, replacing: .object([]))
        }
        // The other stores have no such ids.
        #expect(DocumentCellViewerSheet.text(of: Self.bare, kind: .search).contains("-1"))
    }

    @Test func theMenuOffersEachVectorOrTheClickedOne() async throws {
        // A menu sends its action through the application.
        _ = NSApplication.shared
        let documents = await buffer([Self.whole])
        let coordinator = DocumentGridView.Coordinator(), table = ClickedTable(), menu = NSMenu()
        var similar: [(PointID, VectorField)] = [], copied: [VectorField] = []
        coordinator.tableView = table
        var grid = DocumentGridView(buffer: documents)
        grid.points = PointGrid(
            fields: [title, words], onFindSimilar: { similar.append(($0, $1)) }, onCopyVector: { copied.append($1) }
        )
        coordinator.parent = grid
        coordinator.sync(buffer: documents)

        coordinator.menuNeedsUpdate(menu)
        #expect(menu.items.map(\.title) == [L("Find Similar"), L("Copy Vector")])
        let vectors = try #require(menu.items.first?.submenu)
        #expect(vectors.items.map(\.title) == [title.summary, words.summary])
        vectors.performActionForItem(at: 1)

        table.column = 2
        coordinator.menuNeedsUpdate(menu)
        #expect(menu.items.map(\.title) == ["\(L("Find Similar")): title", "\(L("Copy Vector")): title"])
        menu.performActionForItem(at: 0)
        menu.performActionForItem(at: 1)
        #expect(similar.map(\.0) == [.number(.max), .number(.max)])
        #expect(similar.map(\.1) == [words, title])
        #expect(copied == [title])
    }

    /// The search names the point by its id, and Qdrant leaves that point out.
    @Test func similarPointsAreSearchedByTheID() async throws {
        let text = QdrantQueryScript.similar(to: .number(.max), by: words, in: "docs")
        #expect(try search(text) == VectorQuery(.point(.number(.max)), using: "words"))
        let store = PointStore(fields: [title, words])
        let session = GateTestSessions.dataSource(store, protection: ConnectionProtection(isReadOnly: true), kind: .vector)
        let tab = QdrantQueryTabState(title: "Q", rawJSON: text)
        tab.run(session: session, applyWrites: { _ in DataSourceBatchOutcome(succeeded: 0, outcome: .cancelled) })
        #expect(!tab.isDirty)
        await tab.buffer.waitUntilFinished()
        guard case .qdrantSearch("docs", let vector, _, 10, nil)? = store.queries.first else {
            Issue.record("no search")
            return
        }
        #expect(vector == VectorQuery(.point(.number(.max)), using: "words"))
        // The columns come when the vectors are read after the search.
        #expect(tab.resultFields.isEmpty)
        await tab.readVectorFields(on: session)
        #expect(tab.resultFields == [title, words])
        #expect(await store.writes.isEmpty)
    }

    @Test func aVectorThatWasNotLoadedIsCopiedWhole() async throws {
        let store = PointStore(points: [.number(.max): Self.whole])
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let state = collection(store)
        await state.copyVector(title, of: Self.bare, to: pasteboard)
        #expect(state.writeError == nil)
        #expect(pasteboard.string(forType: .string) == "[0.1, 2.0, 3.0, 4.0]")
        await state.copyVector(words, of: Self.whole, to: pasteboard)
        #expect(pasteboard.string(forType: .string) == "{\"indices\": [7, 4294967295], \"values\": [0.5, 1.0]}")
        await state.copyVector(plain, of: Self.whole, to: pasteboard)
        #expect(state.writeError == PointProblem.noVector.errorDescription)
        await collection(PointStore()).copyVector(title, of: Self.bare, to: pasteboard)
        #expect(pasteboard.string(forType: .string)?.hasPrefix("{") == true)
    }

    /// The point is found again by its id, which no filter could say.
    @Test func aPointIsOpenedWholeAndItsChangeIsSaved() async throws {
        let store = PointStore(points: [.number(.max): Self.whole])
        let state = collection(store)
        #expect(await state.whole(Self.bare) == Self.whole)
        #expect(await state.whole(.object([("id", .int(5))])) == nil)
        #expect(state.writeError == PointProblem.gone.errorDescription)

        var sent: [DataSourceChangeSet] = []
        let write: ([DataSourceChangeSet]) async -> DataSourceBatchOutcome = { changes in
            sent += changes
            return DataSourceBatchOutcome(succeeded: 1, affected: 1, outcome: .succeeded)
        }
        #expect(try state.edit(Self.whole, of: Self.whole) == nil)
        let text = DocumentCellViewerSheet.text(of: Self.whole, kind: .vector).replacingOccurrences(of: "\"vi\"", with: "\"en\"")
        let edited = try DocumentCellViewerSheet.parse(text, kind: .vector, replacing: Self.whole)
        let edit = try #require(try state.edit(edited, of: Self.whole))
        #expect(await state.save(edit, of: Self.whole, write: write) == .saved)
        guard case .update("docs", .int(-1), let patch)? = sent.first else {
            Issue.record("expected an update by id")
            return
        }
        #expect(patch == .object([("payload", .object([("lang", .string("en"))]))]))
        let areFiltered = store.queries.contains { query in
            if case .qdrantScroll(_, nil, _, _) = query { false } else { true }
        }
        #expect(!areFiltered)
    }

    /// The grid has the point without its vectors, which are then no change.
    @Test func aPointOfTheUpperHalfIsComparedBeforeItIsDeleted() async {
        let payload = BerryDocument.object([("lang", .string("en"))])
        let changed = BerryDocument.object([("id", .int(-1)), ("payload", payload), ("vector", .vector([1]))])
        for (stored, expected) in [(Self.whole, 1), (changed, 0), (nil, 0)] as [(BerryDocument?, Int)] {
            let points: [PointID: BerryDocument] = stored.map { [.number(.max): $0] } ?? [:]
            let state = collection(PointStore(points: points))
            var sent = 0
            await state.delete([Self.bare], askedBy: nil) { changes, _ in
                sent += changes.count
                return DataSourceBatchOutcome(succeeded: 1, affected: 1, outcome: .succeeded)
            }
            #expect(sent == expected)
            #expect((state.writeError == nil) == (expected == 1))
        }
    }

    @Test func anIDThatIsTakenIsNamedAsTheServerHasIt() async throws {
        let state = collection(PointStore(points: [.number(.max): Self.whole]))
        let new = BerryDocument.object([("id", .int(-1)), ("payload", .object([])), ("vector", .vector([1]))])
        let edit = try #require(try state.edit(new, of: nil))
        let result = await state.save(edit, of: nil) { _ in
            Issue.record("the point that is there was replaced")
            return DataSourceBatchOutcome(succeeded: 1, affected: 1, outcome: .succeeded)
        }
        guard case .refused(let reason) = result else {
            Issue.record("the new point was not refused")
            return
        }
        #expect(reason.contains("18446744073709551615"))
    }

    /// The sheet closes on success, so what was typed and not saved is lost.
    @Test(arguments: [
        (#"{"id": 1, "payload": {}}"#, DocumentEdit.Problem.noVector),
        (#"{"id": 1, "payload": {}, "vector": null}"#, .noVector),
        (#"{"id": 1, "payload": {}, "vector": "abc"}"#, .noVector),
        (#"{"id": 1, "vector": {}}"#, .noVector),
        (#"{"id": 1, "payload": "abc", "vector": [1, 2]}"#, .fieldsNotAnObject("payload")),
        (#"{"id": 1, "payload": {}, "vector": [1, 2], "lang": "vi"}"#, .outsideOfFields("lang", part: "payload")),
        (#"{"id": 2, "payload": {}, "vector": [1, 2]}"#, .changedPointID),
        (#"{"id": 1, "payload": {}, "vector": [1, 2]}"#, nil),
    ] as [(String, DocumentEdit.Problem?)])
    func whatAPointCannotHoldIsNotSaved(text: String, problem: DocumentEdit.Problem?) throws {
        let opened = BerryDocument.object([
            ("id", .int(1)), ("payload", .object([("lang", .string("vi"))])), ("vector", .vector([1, 2])),
        ])
        let edited = try DocumentCellViewerSheet.parse(text, kind: .vector, replacing: opened)
        let state = collection(PointStore())
        if let problem {
            #expect(throws: problem) { try state.edit(edited, of: opened) }
            return
        }
        guard case .update(_, .int(1), let patch)? = try state.edit(edited, of: opened)?.command else {
            Issue.record("expected an update by id")
            return
        }
        #expect(patch == .object([("removedPayload", .array([.string("lang")]))]))
    }

    @Test func browsingAsksForTheVectorsOnlyWhenTheyAreShown() async {
        let store = PointStore(fields: [title])
        let state = collection(store)
        state.run()
        await state.buffer.waitUntilFinished()
        state.loadsVectors = true
        state.run()
        await state.buffer.waitUntilFinished()
        let asked = store.queries.map { query -> Bool? in
            guard case .qdrantScroll(_, _, _, let withVectors) = query else { return nil }
            return withVectors
        }
        #expect(asked == [false, true])
        await state.readVectorFields()
        #expect(state.vectorFields == [title])
    }

    @Test func theAssistantKnowsWhatWasLeftOut() throws {
        func payload(_ text: String, _ events: [DataSourceEvent]) throws -> [String: Any] {
            let query = try #require(try QdrantQueryScript.parse(text).readQuery)
            var summary = AIDataSourceStatement.ReadSummary(of: query)
            for event in events { summary.add(event) }
            return summary.payload
        }
        let page = DataSourceEvent.items(Array(repeating: Self.bare, count: 7))
        let end = DataSourceEvent.complete(DataSourceStats(itemsReturned: 14, duration: .zero, nextPageToken: "n:3"))
        for script in [#"{"collection": "docs"}"#, #"{"collection": "docs", "similar_to": 1}"#] {
            let told = try payload(script, [page, page, end])
            #expect(told["result_count"] as? Int == 14)
            #expect(told["more_available"] as? Bool == true)
            #expect((told["note"] as? String)?.contains("with_vector") == true)
            let sample = try #require(told["sample"] as? [[String: String]])
            #expect(sample.count == 10)
            #expect(sample.allSatisfy { $0["document"]?.contains("18446744073709551615") == true })
        }
        let whole = try payload(#"{"collection": "docs", "with_vector": true}"#, [.items([Self.whole])])
        #expect(whole["note"] == nil)
        #expect(try payload(#"{"collection": "docs"}"#, [])["note"] == nil)
    }

    /// The same gate as every other write: read-only mode refuses it, and
    /// without an answer nothing is written.
    @Test(arguments: [true, false])
    func aWriteOfTheTabGoesThroughTheGate(isReadOnly: Bool) async throws {
        let store = PointStore()
        let session = GateTestSessions.dataSource(
            store, isProduction: true, protection: isReadOnly ? ConnectionProtection(isReadOnly: true) : nil, kind: .vector
        )
        for text in [#"{"op": "delete", "collection": "docs", "ids": [1]}"#,
                     #"{"op": "upsert", "collection": "docs", "points": [{"id": 1, "vector": {"title": [1, 2]}}]}"#] {
            let tab = QdrantQueryTabState(title: "Q", rawJSON: text)
            tab.mode = .json
            tab.run(session: session, applyWrites: { await DataSourceWriteGate.apply($0, on: session, presenter: nil) })
            try await within {
                while await tab.isRunning { try await Task.sleep(nanoseconds: 10_000_000) }
            }
            #expect(store.queries.isEmpty)
        }
        #expect(await store.writes.isEmpty)
    }
}
