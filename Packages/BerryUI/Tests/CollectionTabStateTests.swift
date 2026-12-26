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
    /// What every read answers with.
    private nonisolated let stored: [BerryDocument]
    private nonisolated let box = QueryBox()
    var lastQuery: DataSourceQuery? { box.current }

    init(stored: [BerryDocument] = []) { self.stored = stored }

    func listCollections() async throws -> [CollectionRef] { [] }
    func createCollection(_ ref: CollectionRef, options: BerryDocument) async throws {}

    nonisolated func query(_ request: DataSourceQuery) -> AsyncThrowingStream<DataSourceEvent, Error> {
        box.current = request
        return AsyncThrowingStream { continuation in
            if !stored.isEmpty { continuation.yield(.items(stored)) }
            continuation.yield(.complete(DataSourceStats(itemsReturned: stored.count, duration: .zero)))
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

/// A search store that hands out the versions of one document in turn, as
/// reads by its id find them.
private actor VersionsConnection: DataSourceConnection, DocumentLookup {
    nonisolated let id = UUID()
    private var versions: [BerryDocument?]
    /// What a search finds.
    private nonisolated let found: [BerryDocument]
    private(set) var lookups: [BerryDocument] = []

    init(_ versions: [BerryDocument?], found: [BerryDocument] = []) {
        self.versions = versions
        self.found = found
    }

    func document(_ id: BerryDocument, in collection: String) async throws -> BerryDocument? {
        lookups.append(id)
        return versions.count > 1 ? versions.removeFirst() : versions[0]
    }

    /// Here each version is of another document.
    func documents(_ ids: [BerryDocument], in collection: String) async throws -> [BerryDocument?] {
        lookups += ids
        return versions
    }

    func listCollections() async throws -> [CollectionRef] { [] }
    func createCollection(_ ref: CollectionRef, options: BerryDocument) async throws {}
    nonisolated func query(_ request: DataSourceQuery) -> AsyncThrowingStream<DataSourceEvent, Error> {
        let found = self.found
        return AsyncThrowingStream { continuation in
            if !found.isEmpty { continuation.yield(.items(found)) }
            continuation.yield(.complete(DataSourceStats(itemsReturned: found.count, duration: .zero)))
            continuation.finish()
        }
    }
    func write(_ change: DataSourceChangeSet) async throws -> DataSourceWriteResult { DataSourceWriteResult(affectedCount: 0) }
    nonisolated func cancelCurrentQuery() {}
    nonisolated var introspector: any DataSourceIntrospector { StubIntrospector() }
    func ping() async -> Bool { true }
    func close() async {}
}

extension CollectionTabState {
    /// What the document sheet does once the edit was reviewed. Nil when
    /// nothing changed.
    func save(
        _ edited: BerryDocument, opened: BerryDocument?,
        write: ([DataSourceChangeSet]) async -> DataSourceBatchOutcome
    ) async throws -> SaveResult? {
        guard let change = try edit(edited, of: opened) else { return nil }
        return await save(change, of: opened, write: write)
    }
}

/// Pure text→query-param parsing, `run()`'s query-construction branching, and
/// the edits of a document — no Docker, always runs.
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

    // MARK: - Editing one field of a MongoDB document

    private static let opened = BerryDocument.object([
        ("_id", .objectID("56e1fc72e0c917e9c4714161")),
        ("name", .string("ann")),
        ("createdAt", .date(milliseconds: 1_356_351_330_501)),
        ("owner", .objectID("56e1fc72e0c917e9c4714162")),
        ("photo", .binary(Data([0xFF, 0xFF]))),
    ])

    /// Saves `edited` the way the document sheet does and returns what came
    /// of it, with the changes that reached the server, which holds `stored`
    /// by then.
    private func save(
        _ edited: BerryDocument, opened: BerryDocument? = opened, kind: DataSourceKind = .document,
        stored: BerryDocument? = opened,
        answer: DataSourceBatchOutcome = DataSourceBatchOutcome(succeeded: 1, affected: 1, outcome: .succeeded)
    ) async throws -> (result: CollectionTabState.SaveResult?, changes: [DataSourceChangeSet]) {
        let connection = RecordingConnection(stored: stored.map { [$0] } ?? [])
        let state = CollectionTabState(ref: CollectionRef(name: "users"), kind: kind, connection: connection)
        var sent: [DataSourceChangeSet] = []
        let result = try await state.save(edited, opened: opened) { changes in
            sent += changes
            return answer
        }
        return (result, sent)
    }

    private func edited(replacing text: String, with new: String) throws -> BerryDocument {
        let typed = DocumentCellViewerSheet.text(of: Self.opened, kind: .document).replacingOccurrences(of: text, with: new)
        return try DocumentCellViewerSheet.parse(typed, kind: .document, replacing: Self.opened)
    }

    /// The date, the ObjectId and the bytes beside a changed name are not
    /// part of the update, and so cannot come back as strings.
    @Test func editingOneFieldSendsOnlyThatField() async throws {
        let result = try await save(try edited(replacing: "ann", with: "bob"))
        #expect(result.result == .saved)
        guard case .updateByFilter("users", let filter, let update, multi: false, _)? = result.changes.first else {
            Issue.record("expected an update of one document")
            return
        }
        #expect(filter["_id"] == .objectID("56e1fc72e0c917e9c4714161"))
        #expect(update == .object([("$set", .object([("name", .string("bob"))]))]))
    }

    @Test func aDateIsEditedAsADate() async throws {
        let result = try await save(try edited(replacing: "2012-12-24T12:15:30.501Z", with: "2026-01-31T09:30:00Z"))
        guard case .updateByFilter(_, _, let update, _, _)? = result.changes.first else {
            Issue.record("expected an update")
            return
        }
        #expect(update["$set"]?["createdAt"] == .date(milliseconds: 1_769_851_800_000))
    }

    @Test func savingAnUntouchedDocumentWritesNothing() async throws {
        let result = try await save(try edited(replacing: "nothing in it", with: ""))
        #expect(result.result == nil)
        #expect(result.changes.isEmpty)
    }

    /// Each of these keeps the sheet open with what was edited.
    @Test func whatWasNotSavedIsSaid() async throws {
        let bob = try edited(replacing: "ann", with: "bob")
        let refused = try await save(bob, answer: DataSourceBatchOutcome(succeeded: 0, outcome: .failed("no")))
        #expect(refused.result == .refused("no"))
        let declined = try await save(bob, answer: DataSourceBatchOutcome(succeeded: 0, outcome: .cancelled))
        #expect(declined.result == .refused(WriteNotApprovedError().localizedDescription))
        let otherID = try edited(replacing: "56e1fc72e0c917e9c4714161", with: "56e1fc72e0c917e9c4714169")
        await #expect(throws: DocumentEdit.Problem.changedID) { _ = try await self.save(otherID) }
    }

    /// The update found no document that still holds the opened values.
    @Test func aDocumentThatIsNotAsOpenedIsReadAgain() async throws {
        let bob = try edited(replacing: "ann", with: "bob"), eve = try edited(replacing: "ann", with: "eve")
        let missed = DataSourceBatchOutcome(succeeded: 1, affected: 0, outcome: .succeeded)
        #expect(try await save(bob, stored: eve, answer: missed).result == .changedMeanwhile(eve))
        #expect(try await save(bob, stored: nil, answer: missed).result == .deletedMeanwhile)
        // The answer to an earlier attempt was lost on the way.
        #expect(try await save(bob, stored: bob, answer: missed).result == .saved)
        guard case .refused? = try await save(bob, answer: missed).result else {
            Issue.record("a document that looks as it was opened was taken for saved")
            return
        }
    }

    @Test func aMongoDeleteIsForExactlyTheChosenIDs() async {
        func delete(affected: Int) async -> (changes: [DataSourceChangeSet], error: String?) {
            let state = CollectionTabState(ref: CollectionRef(name: "users"), kind: .document, connection: RecordingConnection())
            var sent: [DataSourceChangeSet] = []
            await state.delete([.object([("_id", .string("ann"))]), .object([("_id", .int(1))])]) { changes in
                sent += changes
                return DataSourceBatchOutcome(succeeded: changes.count, affected: affected, outcome: .succeeded)
            }
            return (sent, state.writeError)
        }
        let both = await delete(affected: 2)
        #expect(both.changes.map { DataSourceCommandPreview.render($0, kind: .document) } == [
            #"db.users.deleteOne({"_id":{"$eq":"ann","$regex":"\\Aann\\z"}})"#, "db.users.deleteOne({ _id: 1 })",
        ])
        #expect(both.error == nil)
        // One of them was gone, or is another document by now.
        let one = await delete(affected: 1)
        #expect(one.error != nil)
    }

    /// Elasticsearch and Qdrant have no update that asks for the old values,
    /// so nothing is sent before the document was read again.
    @Test(arguments: [DataSourceKind.search, .vector])
    func theOtherStoresAreAskedBeforeTheWrite(kind: DataSourceKind) async throws {
        func document(_ name: String) -> BerryDocument {
            let fields = BerryDocument.object([("name", .string(name)), ("n", .int(1))])
            return kind == .search
                ? .object([("_id", .string("1")), ("_source", fields)])
                : .object([("id", .int(1)), ("payload", fields), ("vector", .vector([1, 0.1]))])
        }
        let ann = document("ann"), bob = document("bob"), eve = document("eve")
        let changed = try await save(bob, opened: ann, kind: kind, stored: eve)
        #expect(changed.result == .changedMeanwhile(eve))
        #expect(changed.changes.isEmpty)
        let deleted = try await save(bob, opened: ann, kind: kind, stored: nil)
        #expect(deleted.result == .deletedMeanwhile)
        #expect(deleted.changes.isEmpty)

        let saved = try await save(bob, opened: ann, kind: kind, stored: ann)
        #expect(saved.result == .saved)
        guard case .update("users", _, let patch)? = saved.changes.first else {
            Issue.record("expected an update by id")
            return
        }
        let name = BerryDocument.object([("name", .string("bob"))])
        #expect(patch == (kind == .search ? name : .object([("payload", name)])))
    }

    /// A point that was deleted between the read and the write is an error of
    /// the server, and told apart from another one by reading again.
    @Test func aPointThatIsGoneAtTheWriteIsDeleted() async throws {
        func point(_ name: String) -> BerryDocument {
            .object([("id", .int(1)), ("payload", .object([("name", .string(name))])), ("vector", .vector([1, 0]))])
        }
        func save(_ versions: [BerryDocument?]) async throws -> CollectionTabState.SaveResult? {
            let connection = VersionsConnection(versions)
            let state = CollectionTabState(ref: CollectionRef(name: "users"), kind: .vector, connection: connection)
            return try await state.save(point("bob"), opened: point("ann")) { _ in
                DataSourceBatchOutcome(succeeded: 0, outcome: .failed("HTTP 404: Not found: No point with id 1 found"))
            }
        }
        #expect(try await save([point("ann"), nil]) == .deletedMeanwhile)
        #expect(try await save([point("ann")]) == .refused("HTTP 404: Not found: No point with id 1 found"))
    }

    /// The vector goes first in the request, and stays when the server then
    /// refuses the payload.
    @Test func aVectorThatMayBeSavedIsSaid() async throws {
        func point(_ name: String, _ vector: [Float]) -> BerryDocument {
            .object([("id", .int(1)), ("payload", .object([("name", .string(name))])), ("vector", .vector(vector))])
        }
        let ann = point("ann", [1, 0]), refusal = DataSourceBatchOutcome(succeeded: 0, outcome: .failed("no"))
        let both = try await save(point("bob", [0, 1]), opened: ann, kind: .vector, stored: ann, answer: refusal)
        guard case .refused(let reason)? = both.result else {
            Issue.record("expected the reason")
            return
        }
        #expect(reason.hasPrefix("no\n") && reason.count > 4)
        for one in [point("bob", [1, 0]), point("ann", [0, 1])] {
            let alone = try await save(one, opened: ann, kind: .vector, stored: ann, answer: refusal)
            #expect(alone.result == .refused("no"))
        }
    }

    /// A document of Elasticsearch as it is opened, or as it is read by its
    /// id.
    private static func hit(_ name: String, version: Int64? = nil, routing: String? = "x") -> BerryDocument {
        var parts: [(String, BerryDocument)] = [("_id", .string("1"))]
        if let routing { parts.append(("_routing", .string(routing))) }
        parts.append(("_source", .object([("name", .string(name))])))
        if let version { parts += [("_seq_no", .int(version)), ("_primary_term", .int(1))] }
        return .object(parts)
    }

    /// Saves `bob` in place of `ann` in a store that has `versions`.
    private func saveInSearch(
        _ connection: VersionsConnection, opened: BerryDocument = Self.hit("ann"), edited: BerryDocument = Self.hit("bob"), affected: Int = 1
    ) async throws -> (result: CollectionTabState.SaveResult?, changes: [DataSourceChangeSet]) {
        let state = CollectionTabState(ref: CollectionRef(name: "users"), kind: .search, connection: connection)
        var sent: [DataSourceChangeSet] = []
        let result = try await state.save(edited, opened: opened) { changes in
            sent += changes
            return DataSourceBatchOutcome(succeeded: 1, affected: affected, outcome: .succeeded)
        }
        return (result, sent)
    }

    /// The write asks for the version that was compared with the opened one.
    @Test func anElasticsearchUpdateIsForTheVersionThatWasRead() async throws {
        let connection = VersionsConnection([Self.hit("ann", version: 7)])
        let saved = try await saveInSearch(connection)
        #expect(saved.result == .saved)
        guard case .update(_, let id, _)? = saved.changes.first else {
            Issue.record("expected an update by id")
            return
        }
        let version = ElasticsearchDocumentID.Version(sequenceNumber: 7, primaryTerm: 1)
        #expect(ElasticsearchDocumentID(id) == ElasticsearchDocumentID(id: "1", routing: "x", condition: .version(version)))
        #expect(await connection.lookups == [ElasticsearchDocumentID(id: "1", routing: "x").document])
    }

    /// The page lacks the vectors of the list. They are read when the
    /// document is opened, and so are in the list that is sent.
    @Test func aDocumentOfElasticsearchIsOpenedWithItsVectors() async throws {
        func hit(_ text: String, vector: Bool, version: Int64? = nil) -> BerryDocument {
            var chunk: [(String, BerryDocument)] = [("text", .string(text))]
            if vector { chunk.append(("embedding", .array([.double(0.5)]))) }
            var parts: [(String, BerryDocument)] = [("_id", .string("1"))]
            parts.append(("_source", .object([("chunks", .array([.object(chunk)]))])))
            if let version { parts += [("_seq_no", .int(version)), ("_primary_term", .int(1))] }
            return .object(parts)
        }
        let connection = VersionsConnection([hit("a", vector: true, version: 7)])
        let state = CollectionTabState(ref: CollectionRef(name: "users"), kind: .search, connection: connection)
        let opened = try #require(await state.whole(hit("a", vector: false)))
        #expect(opened == hit("a", vector: true))
        let saved = try await saveInSearch(connection, opened: opened, edited: hit("b", vector: true))
        #expect(saved.result == .saved)
        guard case .update(_, _, let patch)? = saved.changes.first else {
            Issue.record("expected an update by id")
            return
        }
        #expect(patch == hit("b", vector: true)["_source"])
    }

    @Test func aDocumentThatCannotBeReadIsNotOpened() async {
        let state = CollectionTabState(ref: CollectionRef(name: "users"), kind: .search, connection: VersionsConnection([nil]))
        #expect(await state.whole(Self.hit("ann")) == nil)
        #expect(state.writeError != nil)
        // The pages of the other stores have the whole document.
        let mongo = CollectionTabState(ref: CollectionRef(name: "users"), kind: .document, connection: RecordingConnection())
        #expect(await mongo.whole(Self.opened) == Self.opened)
        #expect(mongo.writeError == nil)
    }

    /// The document got another version between the read and the write.
    @Test func anElasticsearchUpdateThatFoundAnotherVersionIsLookedAtAgain() async throws {
        let ann = Self.hit("ann", version: 7)
        let changed = try await saveInSearch(VersionsConnection([ann, Self.hit("eve", version: 8)]), affected: 0)
        // The version is nothing that a person edits.
        #expect(changed.result == .changedMeanwhile(Self.hit("eve")))
        let own = try await saveInSearch(VersionsConnection([ann, Self.hit("bob", version: 8)]), affected: 0)
        #expect(own.result == .saved)
        let gone = try await saveInSearch(VersionsConnection([ann, nil]), affected: 0)
        #expect(gone.result == .deletedMeanwhile)
        guard case .refused? = try await saveInSearch(VersionsConnection([ann, ann]), affected: 0).result else {
            Issue.record("a write that found another version was taken for saved")
            return
        }
    }

    /// What was read once may have been changed since, and a delete would
    /// take that along unseen.
    @Test func elasticsearchDeletesOnlyTheVersionOnTheScreen() async throws {
        func delete(
            _ shown: [BerryDocument], from stored: [BerryDocument?], affected: Int
        ) async -> (changes: [DataSourceChangeSet], error: String?) {
            let connection = VersionsConnection(stored)
            let state = CollectionTabState(ref: CollectionRef(name: "users"), kind: .search, connection: connection)
            var sent: [DataSourceChangeSet] = []
            await state.delete(shown) { changes in
                sent += changes
                return DataSourceBatchOutcome(succeeded: changes.count, affected: affected, outcome: .succeeded)
            }
            return (sent, state.writeError)
        }
        let ann = Self.hit("ann"), bob = Self.hit("bob")
        let both = await delete([ann, bob], from: [Self.hit("ann", version: 7), Self.hit("bob", version: 9)], affected: 2)
        let conditions = both.changes.compactMap { change -> ElasticsearchDocumentID.Condition? in
            if case .delete("users", let id) = change { ElasticsearchDocumentID(id)?.condition } else { nil }
        }
        #expect(conditions == [
            .version(.init(sequenceNumber: 7, primaryTerm: 1)), .version(.init(sequenceNumber: 9, primaryTerm: 1)),
        ])
        #expect(both.error == nil)

        // One that is another by now, or gone, stops all of them.
        for other in [Self.hit("eve", version: 9), nil] {
            let refused = await delete([ann, bob], from: [Self.hit("ann", version: 7), other], affected: 0)
            #expect(refused.changes.isEmpty && refused.error != nil)
        }
        // Changed while the question was open.
        let late = await delete([ann], from: [Self.hit("ann", version: 7)], affected: 0)
        #expect(late.changes.count == 1 && late.error != nil)
    }

    /// Not found by its id is not deleted while a search still finds it on
    /// another shard.
    @Test func aRoutingThatIsNotKnownIsSaid() async throws {
        let opened = Self.hit("ann", routing: nil), edited = Self.hit("bob", routing: nil)
        let hidden = VersionsConnection([nil], found: [Self.hit("ann")])
        let result = try await saveInSearch(hidden, opened: opened, edited: edited)
        guard case .refused(let reason)? = result.result else {
            Issue.record("expected the reason")
            return
        }
        #expect(reason.contains("routing") && result.changes.isEmpty)
        // A search can still find what was deleted a moment ago.
        let deleted = VersionsConnection([nil], found: [opened])
        #expect(try await saveInSearch(deleted, opened: opened, edited: edited).result == .deletedMeanwhile)
        #expect(try await saveInSearch(VersionsConnection([nil], found: [Self.hit("ann")])).result == .deletedMeanwhile)
    }

    /// A write under an id that exists would replace what is there.
    @Test func aNewDocumentUnderATakenIDIsNotSaved() async throws {
        func refusal(_ result: CollectionTabState.SaveResult?) -> String? {
            if case .refused(let reason)? = result { reason } else { nil }
        }
        let typed = BerryDocument.object([("_id", .string("1")), ("name", .string("bob"))])
        func insert(over stored: BerryDocument?) async throws -> CollectionTabState.SaveResult? {
            let connection = VersionsConnection([stored])
            let state = CollectionTabState(ref: CollectionRef(name: "users"), kind: .search, connection: connection)
            return try await state.save(typed, opened: nil) { _ in
                DataSourceBatchOutcome(succeeded: 1, affected: 0, outcome: .succeeded)
            }
        }
        let other = refusal(try await insert(over: Self.hit("ann", version: 1)))
        #expect(other?.contains("“1”") == true)
        // The own one, from an attempt whose answer was lost.
        #expect(try await insert(over: Self.hit("bob", version: 1)) == .saved)
        #expect(refusal(try await insert(over: nil)) != nil)

        func point(_ name: String) -> BerryDocument {
            .object([("id", .int(1)), ("vector", .vector([1, 0])), ("payload", .object([("name", .string(name))]))])
        }
        let taken = try await save(point("bob"), opened: nil, kind: .vector, stored: point("ann"))
        #expect(refusal(taken.result)?.contains("“1”") == true && taken.changes.isEmpty)
        let own = try await save(point("bob"), opened: nil, kind: .vector, stored: point("bob"))
        #expect(own.result == .saved && own.changes.isEmpty)
        let new = try await save(point("bob"), opened: nil, kind: .vector, stored: nil)
        #expect(new.result == .saved && new.changes.count == 1)
    }

    @Test func aNewDocumentIsInsertedWithItsTypes() async throws {
        let document = try DocumentCellViewerSheet.parse(
            #"{"at": {"$date": "2026-01-31T09:30:00Z"}}"#, kind: .document, replacing: .object([])
        )
        let result = try await save(document, opened: nil)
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
        let typed = DocumentCellViewerSheet.text(of: opened, kind: .vector).replacingOccurrences(of: "\"x\"", with: "\"y\"")
        let parsed = try DocumentCellViewerSheet.parse(typed, kind: .vector, replacing: opened)
        let result = try await save(parsed, opened: opened, kind: .vector, stored: opened)
        guard case .update("users", .int(1), let patch)? = result.changes.first else {
            Issue.record("expected an update by id")
            return
        }
        #expect(patch == .object([("payload", .object([("$date", .string("y"))]))]))
        #expect(throws: ExtendedJSONError.notADocument) {
            try DocumentCellViewerSheet.parse("[1]", kind: .vector, replacing: opened)
        }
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
        state.filterText = "{\"category\": \"docs\"}"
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
        state.filterText = "{\"category\": \"docs\"}"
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
