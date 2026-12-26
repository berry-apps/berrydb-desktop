import BerryDataSourceKit
import Testing

@testable import BerryUI

@Suite("Elasticsearch query DSL")
struct ElasticsearchQueryScriptTests {
    @Test func parsesSearchWithAllFields() throws {
        let q = try ElasticsearchQueryScript.parse("""
        { "index": "logs", "query": { "match": { "level": "error" } }, "from": 10, "size": 25 }
        """)
        guard case let .search(index, query, from, size, parts) = q else {
            Issue.record("expected .search, got \(q)"); return
        }
        #expect(index == "logs")
        #expect(from == 10)
        #expect(size == 25)
        #expect(parts == .null)
        #expect(query == .object([("match", .object([("level", .string("error"))]))]))

        guard case .esSearch = q.readQuery else { Issue.record("readQuery not esSearch"); return }
        #expect(q.isWrite == false)
        #expect(q.changeSets == nil)
    }

    @Test func defaultsFromAndSizeWhenOmitted() throws {
        let q = try ElasticsearchQueryScript.parse(#"{ "index": "logs" }"#)
        guard case let .search(_, query, from, size, _) = q else { Issue.record("expected .search"); return }
        #expect(from == 0)
        #expect(size == nil)
        #expect(query == .null)
    }

    @Test func keepsTheOtherPartsOfTheBody() throws {
        let text = #"{"index":"logs","size":0,"aggs":{"levels":{"terms":{"field":"level"}}},"sort":[{"at":"desc"}]}"#
        let q = try ElasticsearchQueryScript.parse(text)
        guard case let .search(_, _, _, size, parts) = q else { Issue.record("expected .search"); return }
        #expect(size == 0)
        #expect(parts["aggs"]?["levels"]?["terms"]?["field"] == .string("level"))
        #expect(parts["sort"] == .array([.object([("at", .string("desc"))])]))
        #expect(!q.isWrite)
        #expect(try ElasticsearchQueryScript.parse(ElasticsearchQueryScript.json(for: q)) == q)
        guard case .esSearch(_, _, _, _, let sent) = q.readQuery else { Issue.record("readQuery not esSearch"); return }
        #expect(sent == parts)
    }

    /// Left out without a word, such a part would change what the result
    /// means.
    @Test func namesThePartsItDoesNotSupport() {
        func refusal(_ text: String) -> String? {
            do { _ = try ElasticsearchQueryScript.parse(text); return nil } catch { return error.localizedDescription }
        }
        let vectors = refusal(#"{"index":"i","knn":{"field":"v"},"aggs":{},"suggest":{}}"#)
        #expect(vectors?.contains("\"knn\", \"suggest\"") == true)
        #expect(refusal(#"{"index":"i","agg":{}}"#)?.contains("\"agg\"") == true)
        #expect(refusal(#"{"op":"scroll","index":"i","sort":["at"]}"#)?.contains("\"sort\"") == true)
        #expect(refusal(#"{"op":"scroll","index":"i","from":0,"size":10}"#) == nil)
        #expect(refusal(#"{"index":"i","sort":{"a":"asc","b":"desc"}}"#)?.contains("[{") == true)
        #expect(refusal(#"{"index":"i","sort":{"a":"asc"}}"#) == nil)
    }

    /// The size of the driver in its place would be a part left out.
    @Test func aSizeIsAWholeNumber() throws {
        func size(_ text: String) throws -> Int? {
            guard case let .search(_, _, _, size, _) = try ElasticsearchQueryScript.parse(text) else { return nil }
            return size
        }
        #expect(try size(#"{"index":"i","size":"20"}"#) == 20)
        #expect(try size(#"{"index":"i","size":null}"#) == nil)
        for wrong in ["1.5", "\"many\"", "[1]"] {
            #expect(throws: ElasticsearchQueryError.needsWholeNumber("size")) {
                try ElasticsearchQueryScript.parse(#"{"index":"i","size":\#(wrong)}"#)
            }
        }
    }

    /// Read as "every document", this would empty the index.
    @Test func refusesAQueryThatIsNoObject() {
        #expect(throws: ElasticsearchQueryError.queryNotObject) {
            try ElasticsearchQueryScript.parse(#"{"op":"delete_by_query","index":"i","query":"level:debug"}"#)
        }
    }

    @Test @MainActor func aggregationsAreShownWhenThereAreNoDocuments() async {
        @MainActor func state(documents: [BerryDocument], aggregations: String?) async -> ElasticsearchQueryTabState {
            let tab = ElasticsearchQueryTabState(title: "E")
            tab.buffer.consume(AsyncThrowingStream { continuation in
                if !documents.isEmpty { continuation.yield(.items(documents)) }
                continuation.yield(.complete(DataSourceStats(
                    itemsReturned: documents.count, duration: .zero, aggregations: aggregations
                )))
                continuation.finish()
            })
            await tab.buffer.waitUntilFinished()
            return tab
        }
        let document = BerryDocument.object([("_id", .string("1"))])
        #expect(await state(documents: [], aggregations: "{}").shownPart == .aggregations)
        #expect(await state(documents: [], aggregations: nil).shownPart == .documents)
        let both = await state(documents: [document], aggregations: "{}")
        #expect(both.shownPart == .documents)
        both.chosenPart = .aggregations
        #expect(both.shownPart == .aggregations)
    }

    @Test func explicitScrollOp() throws {
        let q = try ElasticsearchQueryScript.parse(#"{ "op": "scroll", "index": "logs", "query": { "match_all": {} } }"#)
        guard case let .scroll(index, query) = q else { Issue.record("expected .scroll"); return }
        #expect(index == "logs")
        #expect(query == .object([("match_all", .object([]))]))
        guard case .esScroll = q.readQuery else { Issue.record("readQuery not esScroll"); return }
    }

    @Test func parsesIndexOpToInsertChangeSet() throws {
        let q = try ElasticsearchQueryScript.parse("""
        { "op": "index", "index": "logs", "document": { "level": "info", "message": "hello" } }
        """)
        guard case let .index(index, document) = q else { Issue.record("expected .index"); return }
        #expect(index == "logs")
        #expect(q.isWrite)
        let changes = try #require(q.changeSets)
        #expect(changes.count == 1)
        guard case let .insert(c, doc) = changes[0] else { Issue.record("expected .insert"); return }
        #expect(c == "logs")
        #expect(doc == document)
        #expect(doc["level"] == .string("info"))
    }

    @Test func parsesUpdateOpToUpdateChangeSet() throws {
        let q = try ElasticsearchQueryScript.parse(#"{ "op": "update", "index": "logs", "id": "abc", "doc": { "level": "warn" } }"#)
        guard case let .update(index, id, doc) = q else { Issue.record("expected .update"); return }
        #expect(index == "logs")
        #expect(id == "abc")
        let changes = try #require(q.changeSets)
        guard case let .update(_, changeID, patch) = changes[0] else { Issue.record("expected .update change"); return }
        #expect(changeID == .string("abc"))
        #expect(patch == doc)
    }

    @Test func parsesDeleteOpToDeleteChangeSet() throws {
        let q = try ElasticsearchQueryScript.parse(#"{ "op": "delete", "index": "logs", "id": "abc" }"#)
        guard case let .delete(index, id) = q else { Issue.record("expected .delete"); return }
        #expect(index == "logs")
        #expect(id == "abc")
        let changes = try #require(q.changeSets)
        guard case let .delete(_, changeID) = changes[0] else { Issue.record("expected .delete change"); return }
        #expect(changeID == .string("abc"))
    }

    @Test func parsesDeleteByQueryOpToDeleteByFilterChangeSet() throws {
        let q = try ElasticsearchQueryScript.parse("""
        { "op": "delete_by_query", "index": "logs", "query": { "term": { "level": "debug" } } }
        """)
        guard case let .deleteByQuery(index, query) = q else { Issue.record("expected .deleteByQuery"); return }
        #expect(index == "logs")
        let changes = try #require(q.changeSets)
        guard case let .deleteByFilter(_, filter, multi) = changes[0] else { Issue.record("expected .deleteByFilter change"); return }
        #expect(filter == query)
        #expect(multi)
    }

    @Test func roundTripsThroughJSON() throws {
        for text in [
            #"{ "index": "logs", "query": { "match": { "level": "error" } }, "from": 0, "size": 50 }"#,
            #"{ "index": "logs" }"#,
            #"{ "op": "delete", "index": "logs", "id": "abc" }"#,
            #"{ "op": "update", "index": "logs", "id": "abc", "doc": { "level": "warn" } }"#,
        ] {
            let once = try ElasticsearchQueryScript.parse(text)
            let twice = try ElasticsearchQueryScript.parse(ElasticsearchQueryScript.json(for: once))
            #expect(once == twice, "round trip changed \(text)")
        }
    }

    @Test func reportsErrors() {
        func err(_ text: String) -> ElasticsearchQueryError? {
            do { _ = try ElasticsearchQueryScript.parse(text); return nil }
            catch let e as ElasticsearchQueryError { return e }
            catch { return nil }
        }
        #expect(err("   ") == .empty)
        #expect(err("not json") == .notJSON)
        #expect(err("[1,2,3]") == .notObject)
        #expect(err(#"{ "query": {} }"#) == .missingIndex)
        #expect(err(#"{ "op": "index", "index": "i" }"#) == .indexNeedsDocument)
        #expect(err(#"{ "op": "update", "index": "i" }"#) == .updateNeedsIDAndDoc)
        #expect(err(#"{ "op": "update", "index": "i", "id": "x" }"#) == .updateNeedsIDAndDoc)
        #expect(err(#"{ "op": "delete", "index": "i" }"#) == .deleteNeedsID)
        #expect(err(#"{ "op": "explode", "index": "i" }"#) == .invalidOp("explode"))
    }
}
