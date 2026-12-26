import BerryDataSourceKit
import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverElasticsearch

extension BerryDocument {
    /// The fields of a JSON document come in no order.
    fileprivate var sortedByName: BerryDocument {
        switch self {
        case .array(let items): return .array(items.map(\.sortedByName))
        case .object(let fields):
            let sorted = fields.sorted { $0.0 < $1.0 }
            return .object(sorted.map { ($0.0, $0.1.sortedByName) })
        default: return self
        }
    }
}

/// Runs against a real Elasticsearch from `BERRYDB_TEST_ELASTICSEARCH`
/// (`host:port`, see Tests/docker/compose.yml); skipped when the env var is
/// unset (see Tests/docker/compose.yml).
@Suite("Elasticsearch driver conformance", .enabled(if: ElasticsearchTestServer.elasticsearch != nil))
struct ElasticsearchConformanceTests {
    private var server: ElasticsearchTestServer { ElasticsearchTestServer.elasticsearch! }

    private func makeConfig() -> ConnectionConfig {
        ConnectionConfig(driver: .elasticsearch, name: "test", host: server.host, port: server.port, tlsMode: .disable)
    }

    private func makeConnection() throws -> ElasticsearchConnection {
        try ElasticsearchConnection(config: makeConfig())
    }

    private func deleteIndex(_ name: String) async {
        var req = URLRequest(url: URL(string: "http://\(server.host):\(server.port)/\(name)")!)
        req.httpMethod = "DELETE"
        _ = try? await URLSession.shared.data(for: req)
    }

    /// Indexes `count` trivial documents in one `_bulk` call — fast setup for
    /// the multi-page scroll test, which needs more documents than one page
    /// (`ElasticsearchConnection.batchSize`) holds.
    private func bulkIndex(_ name: String, count: Int) async throws {
        var lines = ""
        for i in 0..<count {
            lines += "{\"index\":{\"_index\":\"\(name)\"}}\n"
            lines += "{\"n\":\(i)}\n"
        }
        var req = URLRequest(url: URL(string: "http://\(server.host):\(server.port)/_bulk?refresh=true")!)
        req.httpMethod = "POST"
        req.setValue("application/x-ndjson", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data(lines.utf8)
        let (data, response) = try await URLSession.shared.data(for: req)
        let http = response as? HTTPURLResponse
        #expect(http?.statusCode == 200, "bulk index failed: \(String(data: data, encoding: .utf8) ?? "")")
    }

    private func scrollAll(_ connection: ElasticsearchConnection, index: String) async throws -> [BerryDocument] {
        var items: [BerryDocument] = []
        var token: String?
        repeat {
            var page: [BerryDocument] = []
            for try await event in connection.query(.esScroll(index: index, query: .null, pageToken: token)) {
                switch event {
                case .items(let batch): page += batch
                case .complete(let stats): token = stats.nextPageToken
                }
            }
            items += page
        } while token != nil
        return items
    }

    @Test func listCollectionsIncludesCreatedIndex() async throws {
        let name = "berry_conf_\(UUID().uuidString.prefix(8).lowercased())"
        let connection = try makeConnection()
        defer { Task { await connection.close(); await deleteIndex(name) } }
        try await connection.createCollection(CollectionRef(name: name), options: .object([]))

        let collections = try await connection.listCollections()
        #expect(collections.contains { $0.name == name })
    }

    @Test func insertSearchUpdateDeleteRoundTrip() async throws {
        let name = "berry_conf_\(UUID().uuidString.prefix(8).lowercased())"
        let connection = try makeConnection()
        defer { Task { await connection.close(); await deleteIndex(name) } }
        try await connection.createCollection(CollectionRef(name: name), options: .object([]))

        var ids: [String] = []
        for i in 0..<3 {
            let document = BerryDocument.object([("label", .string("item-\(i)")), ("n", .int(Int64(i)))])
            let result = try await connection.write(.insert(collection: name, document: document))
            #expect(result.affectedCount == 1)
            guard case .string(let id)? = result.insertedID else {
                Issue.record("expected an insertedID string")
                continue
            }
            ids.append(id)
        }

        // Query DSL search matching one document by an exact numeric field
        // (a `term` query on `n`, not `match` on `label`: dynamic mapping
        // maps `label` as analyzed `text`, whose standard analyzer tokenizes
        // "item-1" into "item"/"1" — a `match` on it would match all 3 docs).
        var searched: [BerryDocument] = []
        for try await event in connection.query(
            .esSearch(index: name, query: .object([("term", .object([("n", .int(1))]))]), from: 0, size: 10)
        ) {
            if case .items(let batch) = event { searched += batch }
        }
        #expect(searched.count == 1)
        if case .object(let fields)? = searched.first, case .string(let label)? = BerryDocument.object(fields)["_source"]?["label"] {
            #expect(label == "item-1")
        } else {
            Issue.record("expected a _source.label field on the search hit")
        }

        // Partial update — only the patched field changes.
        let updateResult = try await connection.write(.update(
            collection: name, id: .string(ids[0]), patch: .object([("label", .string("updated"))])
        ))
        #expect(updateResult.affectedCount == 1)
        let updated = try await connection.document(.string(ids[0]), in: name)
        #expect(updated?["_source"]?["label"] == .string("updated"))
        #expect(updated?["_source"]?["n"] == .int(0))

        // Delete a single document by id.
        let deleteResult = try await connection.write(.delete(collection: name, id: .string(ids[0])))
        #expect(deleteResult.affectedCount == 1)

        let remaining = try await scrollAll(connection, index: name)
        #expect(remaining.count == 2)
        #expect(try await connection.document(.string(ids[0]), in: name) == nil)
    }

    /// The edits a partial document can say, and those that take a script.
    @Test func anEditSetsAndRemovesFieldsAndLeavesTheOthers() async throws {
        let name = "berry_conf_\(UUID().uuidString.prefix(8).lowercased())"
        let connection = try makeConnection()
        defer { Task { await connection.close(); await deleteIndex(name) } }
        try await connection.createCollection(CollectionRef(name: name), options: .object([]))
        let id = BerryDocument.string("edited")
        let first = #"{"keep":{"b":1},"a":{"b":1,"c":"x"},"list":[{"y":1},{"y":2}],"n":5,"old":"gone"}"#
        guard case .object(let fields) = try ExtendedJSON.read(first, as: .plainJSON) else { return }
        _ = try await connection.write(.insert(collection: name, document: .object([("_id", id)] + fields)))

        for text in [
            #"{"keep":{"b":1},"a":{"b":7,"c":"x"},"list":[{"y":1},{"y":3}],"n":5,"old":"gone","new":{"in":{"deep":2}}}"#,
            #"{"keep":{"b":1},"a":{"b":8},"list":[],"n":6,"new":{"in":{}}}"#,
        ] {
            let read = try #require(try await connection.document(id, in: name))
            let opened = ElasticsearchDocumentID.withoutVersion(read)
            let source = try ExtendedJSON.read(text, as: .plainJSON)
            let edited = BerryDocument.object([("_id", id), ("_source", source)])
            let edit = try #require(try DocumentEdit(of: opened, to: edited, in: name, kind: .search))
            #expect(try await connection.write(edit.command(on: read)).affectedCount == 1)
            // The version is another one now, so nothing is written again.
            #expect(try await connection.write(edit.command(on: read)).affectedCount == 0)
            let stored = try #require(try await connection.document(id, in: name))
            #expect(stored["_source"]?.sortedByName == source.sortedByName)
            #expect(edit.isApplied(to: stored, kind: .search))
        }
    }

    /// A list goes to the server as a whole, so what the opened document
    /// lacks of it would be deleted.
    @Test func theVectorsInAListOutliveAnEditBesideThem() async throws {
        let name = "berry_conf_\(UUID().uuidString.prefix(8).lowercased())"
        let connection = try makeConnection()
        defer { Task { await connection.close(); await deleteIndex(name) } }
        var request = URLRequest(url: try #require(URL(string: "http://\(server.host):\(server.port)/\(name)")))
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // An indexed vector is kept at unit length and comes back rounded.
        let vector = #""embedding":{"type":"dense_vector","dims":2,"index":false}"#
        let chunks = #""chunks":{"type":"nested","properties":{"text":{"type":"text"},\#(vector)}}"#
        request.httpBody = Data(#"{"mappings":{"properties":{"title":{"type":"text"},\#(vector),\#(chunks)}}}"#.utf8)
        let (_, response) = try await URLSession.shared.data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)

        let id = BerryDocument.string("1")
        let first = #"{"title":"a","embedding":[0.5,0.25],"chunks":[{"text":"x","embedding":[0.75,0.5]},{"text":"y"}]}"#
        guard case .object(let fields) = try ExtendedJSON.read(first, as: .plainJSON) else { return }
        _ = try await connection.write(.insert(collection: name, document: .object([("_id", id)] + fields)))
        // Otherwise the test shows nothing.
        let shown = try #require(try await scrollAll(connection, index: name).first)
        #expect(shown["_source"]?["chunks"]?.value(at: ["0", "embedding"]) == nil)

        for (old, new) in [("\"x\"", "\"edited\""), ("\"a\"", "\"b\"")] {
            let read = try #require(try await connection.document(id, in: name))
            #expect(read["_source"]?.value(at: ["embedding", "1"]) == .double(0.25))
            #expect(read["_source"]?.value(at: ["chunks", "0", "embedding", "0"]) == .double(0.75))
            let opened = ElasticsearchDocumentID.withoutVersion(read)
            let source = ExtendedJSON.text(opened["_source"] ?? .null).replacingOccurrences(of: old, with: new)
            let edited = try BerryDocument.object([("_id", id), ("_source", ExtendedJSON.read(source, as: .plainJSON))])
            let edit = try #require(try DocumentEdit(of: opened, to: edited, in: name, kind: .search))
            #expect(edit.changes.count == 1)
            #expect(try await connection.write(edit.command(on: read)).affectedCount == 1)
            let stored = try #require(try await connection.document(id, in: name))
            #expect(edit.isApplied(to: stored, kind: .search))
            let others = DocumentDifference(from: opened["_source"] ?? .null, to: stored["_source"] ?? .null, kind: .search)
            #expect(others.changes.map(\.path) == edit.changes.map(\.path))
        }

        // A page and a read of its documents leave out the same, so that a
        // delete can compare them. The version is the one that is deleted.
        let page = try #require(try await scrollAll(connection, index: name).first)
        let ids = [id, .string("none")]
        let found = try await connection.documents(ids, in: name)
        let current = try #require(found[0])
        #expect(found.count == 2 && found[1] == nil)
        #expect(DocumentDifference(from: page["_source"] ?? .null, to: current["_source"] ?? .null, kind: .search).isEmpty)
        let target = try #require(ElasticsearchDocumentID(current)).document
        _ = try await connection.write(.update(collection: name, id: id, patch: .object([("title", .string("c"))])))
        #expect(try await connection.write(.delete(collection: name, id: target)).affectedCount == 0)
        let latest = try #require(try await connection.document(id, in: name))
        let last = try #require(ElasticsearchDocumentID(latest)).document
        #expect(try await connection.write(.delete(collection: name, id: last)).affectedCount == 1)
        #expect(try await connection.write(.delete(collection: name, id: last)).affectedCount == 0)
    }

    @Test func aNewDocumentLeavesTheOneWithItsID() async throws {
        let name = "berry_conf_\(UUID().uuidString.prefix(8).lowercased())"
        let connection = try makeConnection()
        defer { Task { await connection.close(); await deleteIndex(name) } }
        func insert(_ n: Int64) async throws -> Int {
            let document = BerryDocument.object([("_id", .string("1")), ("n", .int(n))])
            let edit = try DocumentEdit(inserting: document, into: name, kind: .search)
            return try await connection.write(edit.command).affectedCount
        }
        #expect(try await insert(1) == 1)
        #expect(try await insert(2) == 0)
        let stored = try #require(try await connection.document(.string("1"), in: name))
        #expect(stored["_source"] == .object([("n", .int(1))]))
    }

    /// Without its routing the server looks for the document on another shard.
    /// With eight shards some of the ten ids are on another one than their
    /// routing says.
    @Test func aDocumentWithARoutingIsFoundEditedAndDeleted() async throws {
        let name = "berry_conf_\(UUID().uuidString.prefix(8).lowercased())"
        let connection = try makeConnection()
        defer { Task { await connection.close(); await deleteIndex(name) } }
        func send(_ method: String, _ path: String, _ body: String) async throws {
            var request = URLRequest(url: try #require(URL(string: "http://\(server.host):\(server.port)/\(name)\(path)")))
            request.httpMethod = method
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data(body.utf8)
            let (_, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            #expect((200..<300).contains(status))
        }
        try await send("PUT", "", #"{"settings":{"number_of_shards":8,"number_of_replicas":0}}"#)
        for number in 0..<10 { try await send("PUT", "/_doc/\(number)?routing=a%2Bb&refresh=true", #"{"n":1}"#) }

        let documents = try await scrollAll(connection, index: name)
        #expect(documents.count == 10)
        for opened in documents {
            let id = try #require(ElasticsearchDocumentID(opened))
            #expect(id.routing == "a+b")
            let read = try #require(try await connection.document(id.document, in: name))
            let edited = BerryDocument.object([
                ("_id", .string(id.id)), ("_routing", .string("a+b")), ("_source", .object([("n", .int(2))])),
            ])
            let edit = try #require(try DocumentEdit(
                of: ElasticsearchDocumentID.withoutVersion(read), to: edited, in: name, kind: .search
            ))
            #expect(try await connection.write(edit.command(on: read)).affectedCount == 1)
            _ = try await connection.write(.delete(collection: name, id: id.document))
        }
        #expect(try await scrollAll(connection, index: name).isEmpty)
    }

    @Test func deleteWithoutIDDeletesWholeIndex() async throws {
        let name = "berry_conf_\(UUID().uuidString.prefix(8).lowercased())"
        let connection = try makeConnection()
        defer { Task { await connection.close(); await deleteIndex(name) } }
        try await connection.createCollection(CollectionRef(name: name), options: .object([]))

        for i in 0..<2 {
            _ = try await connection.write(.insert(collection: name, document: .object([("n", .int(Int64(i)))])))
        }

        let result = try await connection.write(.deleteByFilter(collection: name, filter: .object([]), multi: true))
        #expect(result.affectedCount == 2)

        let remaining = try await scrollAll(connection, index: name)
        #expect(remaining.isEmpty)
    }

    @Test func deleteByFilterDeletesOnlyMatchingDocuments() async throws {
        let name = "berry_conf_\(UUID().uuidString.prefix(8).lowercased())"
        let connection = try makeConnection()
        defer { Task { await connection.close(); await deleteIndex(name) } }
        try await connection.createCollection(CollectionRef(name: name), options: .object([]))

        for i in 0..<4 {
            _ = try await connection.write(.insert(
                collection: name, document: .object([("group", .string(i < 2 ? "a" : "b"))])
            ))
        }

        let result = try await connection.write(.deleteByFilter(
            collection: name, filter: .object([("match", .object([("group", .string("a"))]))]), multi: true
        ))
        #expect(result.affectedCount == 2)

        let remaining = try await scrollAll(connection, index: name)
        #expect(remaining.count == 2)
    }

    @Test func scrollPaginatesAcrossMultiplePages() async throws {
        let name = "berry_conf_\(UUID().uuidString.prefix(8).lowercased())"
        defer { Task { await deleteIndex(name) } }
        // ElasticsearchConnection.batchSize is 500 (the low end of the
        // 500-1000 rows per batch) — insert more than one page's worth to
        // force real PIT + search_after continuation, not just the
        // single-page-covers-everything path.
        try await bulkIndex(name, count: 520)

        let connection = try makeConnection()
        defer { Task { await connection.close() } }

        var pageCount = 0
        var total = 0
        var token: String?
        repeat {
            var itemsThisPage = 0
            for try await event in connection.query(.esScroll(index: name, query: .null, pageToken: token)) {
                switch event {
                case .items(let batch): itemsThisPage += batch.count
                case .complete(let stats): token = stats.nextPageToken
                }
            }
            total += itemsThisPage
            pageCount += 1
        } while token != nil
        #expect(total == 520)
        #expect(pageCount == 2)
    }

    @Test func pingAndCloseWork() async throws {
        let connection = try makeConnection()
        #expect(await connection.ping())
        await connection.close()
        #expect(await connection.ping() == false)
    }

 // MARK: DataSourceDriver entry point

    @Test func driverConnectSucceedsAgainstAReachableServer() async throws {
        let driver = ElasticsearchDriver()
        let connection = try await driver.connect(makeConfig())
        defer { Task { await connection.close() } }
        #expect(await connection.ping())
    }

    @Test func driverConnectFailsFastAgainstAnUnreachableHost() async throws {
        let driver = ElasticsearchDriver()
        let badConfig = ConnectionConfig(
            driver: .elasticsearch, name: "test", host: "127.0.0.1", port: 1, tlsMode: .disable
        )
        await #expect(throws: DataSourceError.self) {
            _ = try await driver.connect(badConfig)
        }
    }

    @Test func introspectorReportsDeclaredMappingFields() async throws {
        let name = "berry_conf_\(UUID().uuidString.prefix(8).lowercased())"
        let connection = try makeConnection()
        defer { Task { await connection.close(); await deleteIndex(name) } }
        try await connection.createCollection(CollectionRef(name: name), options: .object([]))
        _ = try await connection.write(.insert(
            collection: name,
            document: .object([("city", .string("Hanoi")), ("visits", .int(3))])
        ))

        let schema = try await connection.introspector.inferredSchema(of: CollectionRef(name: name), sampleSize: 10)
        #expect(schema["city"] == "text" || schema["city"] == "keyword")
        #expect(schema["visits"] == "long")
    }

    @Test func queryRejectsMongoAndQdrantShapedRequests() async throws {
        let connection = try makeConnection()
        defer { Task { await connection.close() } }
        await #expect(throws: DataSourceError.self) {
            for try await _ in connection.query(.mongoFind(collection: "x", filter: .null, projection: nil, limit: nil)) {}
        }
        await #expect(throws: DataSourceError.self) {
            for try await _ in connection.query(.qdrantSearch(collection: "x", vector: [1], filter: nil, topK: 1, scoreThreshold: nil)) {}
        }
    }

    @Test func updateByFilterIsRejectedAsUnsupported() async throws {
        let connection = try makeConnection()
        defer { Task { await connection.close() } }
        await #expect(throws: DataSourceError.self) {
            _ = try await connection.write(.updateByFilter(
                collection: "test_index", filter: .object([]), update: .object([("x", .int(1))]), multi: true
            ))
        }
    }

    @Test func createIndexAndDropIndexAreRejectedAsUnsupported() async throws {
        let connection = try makeConnection()
        defer { Task { await connection.close() } }
        await #expect(throws: DataSourceError.self) {
            _ = try await connection.write(.createIndex(collection: "test_index", keys: .object([]), options: nil))
        }
        await #expect(throws: DataSourceError.self) {
            _ = try await connection.write(.dropIndex(collection: "test_index", indexName: "x"))
        }
    }
}
