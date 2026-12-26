import BerryDataSourceKit
import Testing

@testable import BerryUI

@Suite("Qdrant query DSL")
struct QdrantQueryScriptTests {
    @Test func parsesVectorSearchWithAllFields() throws {
        let q = try QdrantQueryScript.parse("""
        { "collection": "docs", "vector": [0.1, 0.2], "top": 5,
          "filter": { "lang": "vi" }, "score_threshold": 0.7 }
        """)
        guard case let .search(collection, vector, filter, topK, threshold) = q else {
            Issue.record("expected .search, got \(q)"); return
        }
        #expect(collection == "docs")
        #expect(vector == VectorQuery(.dense([0.1, 0.2])))
        #expect(topK == 5)
        #expect(threshold == 0.7)
        #expect(filter == .object([("lang", .string("vi"))]))

        guard case .qdrantSearch = q.readQuery else { Issue.record("readQuery not qdrantSearch"); return }
        #expect(q.isWrite == false)
        #expect(q.changeSets == nil)
    }

    @Test func defaultsTopKToTenWhenOmitted() throws {
        let q = try QdrantQueryScript.parse(#"{ "collection": "docs", "vector": [1, 2] }"#)
        guard case let .search(_, _, _, topK, threshold) = q else { Issue.record("expected .search"); return }
        #expect(topK == 10)
        #expect(threshold == nil)
    }

    @Test func noVectorParsesAsScroll() throws {
        let q = try QdrantQueryScript.parse(#"{ "collection": "docs", "filter": { "lang": "vi" } }"#)
        guard case let .scroll(collection, filter, withVectors) = q else { Issue.record("expected .scroll"); return }
        #expect(collection == "docs")
        #expect(filter == .object([("lang", .string("vi"))]))
        #expect(!withVectors)
        guard case .qdrantScroll = q.readQuery else { Issue.record("readQuery not qdrantScroll"); return }
    }

    @Test func explicitScrollIgnoresVector() throws {
        let q = try QdrantQueryScript.parse(#"{ "op": "scroll", "collection": "docs", "vector": [1, 2] }"#)
        guard case .scroll = q else { Issue.record("expected .scroll"); return }
    }

    @Test func parsesUpsertToInsertChangeSets() throws {
        let q = try QdrantQueryScript.parse("""
        { "op": "upsert", "collection": "docs",
          "points": [ { "id": 1, "vector": [0.1, 0.2], "payload": { "lang": "vi" } },
                      { "id": 2, "vector": [0.3, 0.4] } ] }
        """)
        guard case let .upsert(collection, points) = q else { Issue.record("expected .upsert"); return }
        #expect(collection == "docs")
        #expect(points.count == 2)
        #expect(q.isWrite)
        let changes = try #require(q.changeSets)
        #expect(changes.count == 2)
        guard case let .insert(c, doc) = changes[0] else { Issue.record("expected .insert"); return }
        #expect(c == "docs")
        #expect(doc["id"] == .int(1))
        #expect(doc["vector"] == .array([.double(0.1), .double(0.2)]))
    }

    @Test func parsesDeleteToDeleteChangeSets() throws {
        let q = try QdrantQueryScript.parse(#"{ "op": "delete", "collection": "docs", "ids": [1, "5c56c793-69f3-4fbf-87e6-c4bf54c28c26"] }"#)
        guard case let .delete(_, ids) = q else { Issue.record("expected .delete"); return }
        #expect(ids == [.int(1), .string("5c56c793-69f3-4fbf-87e6-c4bf54c28c26")])
        let changes = try #require(q.changeSets)
        #expect(changes.count == 2)
        guard case let .delete(_, id) = changes[1] else { Issue.record("expected .delete change"); return }
        #expect(id == ids[1])
    }

    @Test func roundTripsThroughJSON() throws {
        for text in [
            #"{ "collection": "docs", "vector": [0.1, 0.2], "top": 5, "filter": { "lang": "vi" }, "score_threshold": 0.7 }"#,
            #"{ "collection": "docs" }"#,
            #"{ "collection": "docs", "with_vector": true }"#,
            #"{ "collection": "docs", "using": "title", "vector": [[1, 2], [0.5, 0]], "with_vector": true }"#,
            #"{ "collection": "docs", "using": "words", "vector": { "indices": [4294967295, 7], "values": [0.5, 1] } }"#,
            #"{ "collection": "docs", "similar_to": 18446744073709551615 }"#,
            #"{ "collection": "docs", "similar_to": "5c56c793-69f3-4fbf-87e6-c4bf54c28c26", "top": 3 }"#,
            #"{ "op": "delete", "collection": "docs", "ids": [1, 2] }"#,
            #"{ "op": "delete", "collection": "docs", "ids": [18446744073709551615] }"#,
            #"{ "op": "upsert", "collection": "docs", "points": [{ "id": 18446744073709551615, "vector": [1, 2] }] }"#,
        ] {
            let once = try QdrantQueryScript.parse(text)
            let json = QdrantQueryScript.json(for: once)
            let twice = try QdrantQueryScript.parse(json)
            // Compared as text, which has its names sorted: the parser gives
            // the fields of a point in no fixed order.
            #expect(QdrantQueryScript.json(for: twice) == json, "round trip changed \(text)")
        }
    }

    @Test func readsWhatToCompareWith() throws {
        func query(_ text: String) throws -> VectorQuery? {
            guard case let .search(_, vector, _, _, _) = try QdrantQueryScript.parse(text) else { return nil }
            return vector
        }
        let similar = try query(#"{"collection": "docs", "using": "title", "similar_to": 18446744073709551615}"#)
        #expect(similar == VectorQuery(.point(.number(.max)), using: "title"))
        let sparse = try query(#"{"collection": "docs", "using": "words", "vector": {"indices": [1, 5], "values": [0.5, 1]}}"#)
        #expect(sparse == VectorQuery(.sparse(indices: [1, 5], values: [0.5, 1]), using: "words"))
        let several = try query(#"{"collection": "docs", "using": "", "vector": [[1, 2], [3, 4]], "with_vector": ["a"]}"#)
        #expect(several == VectorQuery(.multi([[1, 2], [3, 4]]), loadsVectors: true))
        for text in [#"{"collection": "docs", "vector": []}"#, #"{"collection": "docs", "vector": null, "similar_to": null}"#] {
            #expect(try query(text) == nil, "\(text)")
        }
    }

    /// Read as something else, each of these would run another query.
    @Test func namesWhatItCannotRead() {
        func problem(_ part: String) -> QdrantQueryError? {
            do { _ = try QdrantQueryScript.parse("{\"collection\": \"docs\", \(part)}") } catch { return error as? QdrantQueryError }
            return nil
        }
        let vectors = ["\"0.1, 0.2\"", "[0.1, \"a\"]", "[true]", "[[1], 2]", "{\"indices\": [1.5], \"values\": [1]}", "{\"indices\": [1]}"]
        for vector in vectors { #expect(problem("\"vector\": \(vector)") == .unreadableVector, "\(vector)") }
        for id in ["-1", "1.5", "true", "\"\"", "\"abc\""] { #expect(problem("\"similar_to\": \(id)") == .unreadablePoint, "\(id)") }
        #expect(problem("\"similar_to\": 1, \"vector\": [1]") == .twoTargets)
        #expect(problem("\"filter\": \"lang\"") == .unreadableFilter)
        #expect(problem("\"vector\": [1], \"top\": 1.5") == .needsNumber("top"))
        #expect(problem("\"vector\": [1], \"score_threshold\": \"0,7\"") == .needsNumber("score_threshold"))
        #expect(problem("\"vector\": [1], \"top\": \"5\", \"score_threshold\": null") == nil)
    }

    /// Read as a signed number or a fraction, the id would be that of another
    /// point or of none.
    @Test func aWriteNamesThePointsByTheirIDs() throws {
        let largest = PointID.number(.max).document
        let delete = try QdrantQueryScript.parse(#"{"op": "delete", "collection": "docs", "ids": [18446744073709551615]}"#)
        guard case .delete(_, let id)? = delete.changeSets?.first else {
            Issue.record("no delete")
            return
        }
        #expect(id == largest)
        #expect(QdrantQueryScript.json(for: delete).contains("18446744073709551615"))
        let upsert = try QdrantQueryScript.parse(
            #"{"op": "upsert", "collection": "docs", "points": [{"id": 18446744073709551615, "vector": [1]}, {"vector": [1]}]}"#
        )
        guard case let .upsert(_, points) = upsert else {
            Issue.record("no upsert")
            return
        }
        #expect(points.map { $0["id"] } == [largest, nil])
        #expect(QdrantQueryScript.json(for: upsert).contains("18446744073709551615"))
        for wrong in ["-5", "1.5", "true", "null", "\"abc\"", "18446744073709551616"] {
            for part in ["\"op\": \"delete\", \"ids\": [1, \(wrong)]", "\"op\": \"upsert\", \"points\": [{\"id\": \(wrong), \"vector\": [1]}]"] {
                #expect(throws: QdrantQueryError.unreadablePoint, "\(part)") {
                    try QdrantQueryScript.parse("{\"collection\": \"docs\", \(part)}")
                }
            }
        }
    }

    /// None of the keys makes a query that the write gate does not see.
    @Test func aSearchIsNoWrite() throws {
        for part in [#""vector": [1]"#, #""similar_to": 1"#, #""op": "scroll", "points": [{"id": 1, "vector": [1]}]"#] {
            let query = try QdrantQueryScript.parse("{\"collection\": \"docs\", \(part)}")
            #expect(!query.isWrite && query.changeSets == nil && query.readQuery != nil, "\(part)")
        }
    }

    @Test func writesAVectorWithoutLosingDigits() throws {
        let numbers: [Float] = [0.1, 1e-7, -3, 16_777_217, .greatestFiniteMagnitude]
        let text = QdrantQueryScript.text(of: .dense(numbers))
        #expect(text.hasPrefix("[0.1, "))
        guard case let .search(_, vector, _, _, _) = try QdrantQueryScript.parse("{\"collection\": \"docs\", \"vector\": \(text)}") else {
            Issue.record("no search")
            return
        }
        #expect(vector.target == .dense(numbers))
    }

    @Test func reportsErrors() {
        func err(_ text: String) -> QdrantQueryError? {
            do { _ = try QdrantQueryScript.parse(text); return nil }
            catch let e as QdrantQueryError { return e }
            catch { return nil }
        }
        #expect(err("   ") == .empty)
        #expect(err("not json") == .notJSON)
        #expect(err("[1,2,3]") == .notObject)
        #expect(err(#"{ "vector": [1] }"#) == .missingCollection)
        #expect(err(#"{ "op": "search", "collection": "c" }"#) == .searchNeedsVector)
        #expect(err(#"{ "op": "upsert", "collection": "c", "points": [] }"#) == .upsertNeedsPoints)
        #expect(err(#"{ "op": "upsert", "collection": "c", "points": [ { "id": 1 } ] }"#) == .pointNeedsVector)
        #expect(err(#"{ "op": "delete", "collection": "c" }"#) == .deleteNeedsIDs)
        #expect(err(#"{ "op": "explode", "collection": "c" }"#) == .invalidOp("explode"))
    }
}
