import BerryDataSourceKit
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
    private let points: [PointID: BerryDocument]
    private(set) var writes: [DataSourceChangeSet] = []
    nonisolated var queries: [DataSourceQuery] { log.queries }

    init(fields: [VectorField] = [], points: [PointID: BerryDocument] = [:]) {
        self.fields = fields
        self.points = points
    }

    func vectorFields(of collection: String) async throws -> [VectorField] { fields }
    func point(_ id: PointID, in collection: String) async throws -> BerryDocument? { points[id] }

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
    }

    @Test func aSmallerDistanceIsNearer() {
        #expect(title.isNearestSmallest)
        #expect(!plain.isNearestSmallest)
        #expect(title.summary.contains("title · ") && title.summary.hasSuffix(" · 2 · Euclid"))
    }
}
