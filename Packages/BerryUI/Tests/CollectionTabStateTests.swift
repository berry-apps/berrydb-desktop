import BerryDataSourceKit
import Foundation
import Testing

@testable import BerryUI

/// Records the last `DataSourceQuery` passed to `query(_:)` so `run()`'s
/// branching (search vs. scroll, threshold, payload filter) can be asserted
/// without Docker. Lock-based recording (not actor-hop) for the same reason
/// `QdrantCancelBox`/`MongoCancelBox` are — `query` is `nonisolated`
/// and must record synchronously, before the caller can `await` anything.
private final class QueryBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: DataSourceQuery?
    var current: DataSourceQuery? {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); defer { lock.unlock() }; value = newValue }
    }
}

private struct StubIntrospector: DataSourceIntrospector {
    func collections() async throws -> [CollectionRef] { [] }
    func inferredSchema(of collection: CollectionRef, sampleSize: Int) async throws -> [String: String] { [:] }
}

private actor RecordingConnection: DataSourceConnection {
    nonisolated let id = UUID()
    private nonisolated let box = QueryBox()
    var lastQuery: DataSourceQuery? { box.current }

    func listCollections() async throws -> [CollectionRef] { [] }
    func createCollection(_ ref: CollectionRef, options: BerryDocument) async throws {}

    nonisolated func query(_ request: DataSourceQuery) -> AsyncThrowingStream<DataSourceEvent, Error> {
        box.current = request
        return AsyncThrowingStream { continuation in
            continuation.yield(.complete(DataSourceStats(itemsReturned: 0, duration: .zero)))
            continuation.finish()
        }
    }

    func write(_ change: DataSourceChangeSet) async throws -> DataSourceWriteResult {
        DataSourceWriteResult(affectedCount: 0)
    }

    nonisolated func cancelCurrentQuery() {}
    nonisolated var introspector: any DataSourceIntrospector { StubIntrospector() }
    func ping() async -> Bool { true }
    func close() async {}
}

/// Pure text→query-param parsing, `run()`'s query-construction branching, and
/// edit-in-place id/patch stripping — no Docker,
/// always runs.
@MainActor
@Suite("CollectionTabState parsing")
struct CollectionTabStateTests {
    @Test func parseVectorParsesNumericArray() {
        #expect(CollectionTabState.parseVector("[0.1, 0.2, 3]") == [0.1, 0.2, 3])
    }

    @Test func parseVectorReturnsNilForEmptyOrInvalidText() {
        #expect(CollectionTabState.parseVector("") == nil)
        #expect(CollectionTabState.parseVector("not a vector") == nil)
    }

    @Test func idOfExtractsMongoUnderscoreID() {
        let doc = BerryDocument.object([("_id", .string("abc")), ("name", .string("x"))])
        #expect(CollectionTabState.id(of: doc, kind: .document) == .string("abc"))
    }

    @Test func idOfExtractsQdrantTopLevelID() {
        let doc = BerryDocument.object([("id", .int(7)), ("payload", .object([]))])
        #expect(CollectionTabState.id(of: doc, kind: .vector) == .int(7))
    }

    @Test func patchStripsQdrantIDAndScoreKeepingVectorAndPayload() {
        let edited = BerryDocument.object([
            ("id", .int(1)),
            ("score", .double(0.9)),
            ("vector", .vector([1, 0])),
            ("payload", .object([("label", .string("x"))])),
        ])
        let patch = CollectionTabState.patch(from: edited, kind: .vector)
        #expect(patch == .object([
            ("vector", .vector([1, 0])),
            ("payload", .object([("label", .string("x"))])),
        ]))
    }

    // MARK: - Editing one field of a MongoDB document

    private static let opened = BerryDocument.object([
        ("_id", .objectID("56e1fc72e0c917e9c4714161")),
        ("name", .string("ann")),
        ("createdAt", .date(milliseconds: 1_356_351_330_501)),
        ("owner", .objectID("56e1fc72e0c917e9c4714162")),
        ("photo", .binary(Data([0xFF, 0xFF]))),
    ])

    /// Saves `edited` the way the document sheet does and returns what the
    /// sheet shows, with the changes that reached the server.
    private func save(
        _ edited: BerryDocument, opened: BerryDocument? = opened, kind: DataSourceKind = .document,
        answer: DataSourceBatchOutcome = DataSourceBatchOutcome(succeeded: 1, affected: 1, outcome: .succeeded)
    ) async -> (problem: String?, changes: [DataSourceChangeSet]) {
        let state = CollectionTabState(ref: CollectionRef(name: "users"), kind: kind, connection: RecordingConnection())
        var sent: [DataSourceChangeSet] = []
        let problem = await state.save(edited, opened: opened) { changes in
            sent += changes
            return answer
        }
        return (problem, sent)
    }

    private func edited(replacing text: String, with new: String) throws -> BerryDocument {
        let typed = DocumentCellViewerSheet.text(of: Self.opened, kind: .document).replacingOccurrences(of: text, with: new)
        return try DocumentCellViewerSheet.parse(typed, kind: .document, replacing: Self.opened)
    }

    /// The date, the ObjectId and the bytes beside a changed name are not
    /// part of the update, and so cannot come back as strings.
    @Test func editingOneFieldSendsOnlyThatField() async throws {
        let result = await save(try edited(replacing: "ann", with: "bob"))
        #expect(result.problem == nil)
        guard case .updateByFilter("users", let filter, let update, multi: false)? = result.changes.first else {
            Issue.record("expected an update of one document")
            return
        }
        #expect(filter["_id"] == .objectID("56e1fc72e0c917e9c4714161"))
        #expect(update == .object([("$set", .object([("name", .string("bob"))]))]))
    }

    @Test func aDateIsEditedAsADate() async throws {
        let result = await save(try edited(replacing: "2012-12-24T12:15:30.501Z", with: "2026-01-31T09:30:00Z"))
        guard case .updateByFilter(_, _, let update, _)? = result.changes.first else {
            Issue.record("expected an update")
            return
        }
        #expect(update["$set"]?["createdAt"] == .date(milliseconds: 1_769_851_800_000))
    }

    @Test func savingAnUntouchedDocumentWritesNothing() async throws {
        let result = await save(try edited(replacing: "nothing in it", with: ""))
        #expect(result.problem == nil)
        #expect(result.changes.isEmpty)
    }

    /// Each of these keeps the sheet open with the typed text.
    @Test func whatWasNotSavedIsSaid() async throws {
        let bob = try edited(replacing: "ann", with: "bob")
        let conflict = await save(bob, answer: DataSourceBatchOutcome(succeeded: 1, affected: 0, outcome: .succeeded))
        #expect(conflict.problem?.contains("changed or deleted on the server") == true)
        let refused = await save(bob, answer: DataSourceBatchOutcome(succeeded: 0, outcome: .failed("no")))
        #expect(refused.problem == "no")
        let declined = await save(bob, answer: DataSourceBatchOutcome(succeeded: 0, outcome: .cancelled))
        #expect(declined.problem == WriteNotApprovedError().localizedDescription)
        let otherID = await save(try edited(replacing: "56e1fc72e0c917e9c4714161", with: "56e1fc72e0c917e9c4714169"))
        #expect(otherID.problem?.contains("_id") == true)
        #expect(otherID.changes.isEmpty)
    }

    @Test func aNewDocumentIsInsertedWithItsTypes() async throws {
        let document = try DocumentCellViewerSheet.parse(
            #"{"at": {"$date": "2026-01-31T09:30:00Z"}}"#, kind: .document, replacing: .object([])
        )
        let result = await save(document, opened: nil)
        guard case .insert("users", let inserted)? = result.changes.first else {
            Issue.record("expected an insert")
            return
        }
        guard case .object(let fields) = inserted, case .objectID? = inserted["_id"] else {
            Issue.record("expected a document with an _id")
            return
        }
        #expect(fields.map(\.0) == ["_id", "at"])
        #expect(inserted["at"] == .date(milliseconds: 1_769_851_800_000))
    }

    /// Qdrant and Elasticsearch hold plain JSON, where `$date` is a name.
    @Test func otherStoresStayPlainJSON() async throws {
        let opened = BerryDocument.object([
            ("id", .int(1)), ("payload", .object([("$date", .string("x"))])), ("vector", .vector([0.5])),
        ])
        let typed = DocumentCellViewerSheet.text(of: opened, kind: .vector)
        let parsed = try DocumentCellViewerSheet.parse(typed, kind: .vector, replacing: opened)
        let result = await save(parsed, opened: opened, kind: .vector)
        guard case .update("users", .int(1), let patch)? = result.changes.first else {
            Issue.record("expected an update by id")
            return
        }
        #expect(patch["payload"] == .object([("$date", .string("x"))]))
        #expect(throws: ExtendedJSONError.notADocument) {
            try DocumentCellViewerSheet.parse("[1]", kind: .vector, replacing: opened)
        }
    }

    // MARK: - parseOptionalFilter (Qdrant payload filter)

    @Test func parseOptionalFilterReturnsNilForBlankText() {
        #expect(CollectionTabState.parseOptionalFilter("") == nil)
        #expect(CollectionTabState.parseOptionalFilter("   ") == nil)
    }

    @Test func parseOptionalFilterParsesValidJSONObject() {
        #expect(CollectionTabState.parseOptionalFilter("{\"category\": \"docs\"}")
            == .object([("category", .string("docs"))]))
    }

    @Test func parseOptionalFilterReturnsNilForInvalidJSON() {
        #expect(CollectionTabState.parseOptionalFilter("not json") == nil)
    }

    // MARK: - parseScoreThreshold (Qdrant score threshold)

    @Test func parseScoreThresholdParsesValidNumber() {
        #expect(CollectionTabState.parseScoreThreshold("0.75") == 0.75)
    }

    @Test func parseScoreThresholdReturnsNilForBlankOrInvalidText() {
        #expect(CollectionTabState.parseScoreThreshold("") == nil)
        #expect(CollectionTabState.parseScoreThreshold("   ") == nil)
        #expect(CollectionTabState.parseScoreThreshold("not a number") == nil)
    }

    // MARK: - run() query construction

    @Test func runBuildsQdrantSearchWithThresholdAndPayloadFilter() async {
        let connection = RecordingConnection()
        let state = CollectionTabState(ref: CollectionRef(name: "coll"), kind: .vector, connection: connection)
        state.vectorText = "[0.1, 0.2]"
        state.topK = 5
        state.scoreThresholdText = "0.8"
        state.payloadFilterText = "{\"category\": \"docs\"}"
        state.run()
        await state.buffer.waitUntilFinished()

        guard case .qdrantSearch(let collection, let vector, let filter, let topK, let scoreThreshold)
            = await connection.lastQuery else {
            Issue.record("expected .qdrantSearch")
            return
        }
        #expect(collection == "coll")
        #expect(vector == VectorQuery(.dense([0.1, 0.2])))
        #expect(filter == .object([("category", .string("docs"))]))
        #expect(topK == 5)
        #expect(scoreThreshold == 0.8)
    }

    @Test func runBuildsQdrantScrollWhenVectorTextIsEmpty() async {
        let connection = RecordingConnection()
        let state = CollectionTabState(ref: CollectionRef(name: "coll"), kind: .vector, connection: connection)
        state.payloadFilterText = "{\"category\": \"docs\"}"
        state.run()
        await state.buffer.waitUntilFinished()

        guard case .qdrantScroll(let collection, let filter, let pageToken, let withVectors) = await connection.lastQuery else {
            Issue.record("expected .qdrantScroll")
            return
        }
        #expect(collection == "coll")
        #expect(filter == .object([("category", .string("docs"))]))
        #expect(pageToken == nil)
        #expect(!withVectors)
    }
}
