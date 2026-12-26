import BerryDataSourceKit
import BerryDriverElasticsearch
import BerryDriverKit
import BerryDriverQdrant
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverMongo
@testable import BerryUI

/// A backup and its restore on real servers: each collection is dropped in
/// between and has to come back with what its definition says. Then the copy
/// is replaced by another one, which has to be the same again.
private enum CollectionCopy {
    static func json(_ text: String) throws -> NSDictionary {
        try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? NSDictionary)
    }

    /// Sends a request past the drivers, so that a mistake in one of them
    /// does not make both sides alike.
    @discardableResult
    static func http(_ method: String, _ host: String, _ port: Int, _ path: String, _ body: String? = nil) async throws -> NSDictionary {
        var request = URLRequest(url: try #require(URL(string: "http://\(host):\(port)\(path)")))
        request.httpMethod = method
        request.timeoutInterval = 60
        if let body {
            request.httpBody = Data(body.utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let answer = String(decoding: data, as: UTF8.self)
        try #require((response as? HTTPURLResponse)?.statusCode ?? 0 < 300, "\(method) \(path): \(answer)")
        return try json(answer)
    }

    static func plain(_ definition: BerryDocument?) -> NSDictionary? { definition?.jsonObject as? NSDictionary }

    static func inBundle(_ body: (URL) async throws -> Void) async throws {
        let bundle = FileManager.default.temporaryDirectory.appendingPathComponent("berry-bundle-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: bundle) }
        try await body(bundle)
    }

    static func backUpDropAndRestore(_ names: [String], _ kind: DataSourceKind, _ connection: any DataSourceConnection) async throws {
        try await inBundle { bundle in
            let session = GateTestSessions.dataSource(connection, isProduction: false, kind: kind)
            try await DataSourceBackupService.backup(session: session, collections: names, to: bundle, createdAt: "")
            for name in names { _ = try await connection.write(.dropCollection(collection: name)) }
            let result = try await DataSourceBackupService.restore(session: session, from: bundle, presenter: nil)
            #expect(result.collections == names.count && result.failed == 0, "\(result.failures)")
            #expect(result.refused == [])
            let again = try await DataSourceBackupService.restore(
                session: session, from: bundle, existing: Dictionary(uniqueKeysWithValues: names.map { ($0, .replace) }),
                presenter: GateTestPrompter(.approve)
            )
            #expect(again == result, "\(again.failures)")
            let left = try await connection.listCollections().map(\.name).filter { $0.hasPrefix(names[0]) && $0.contains("-berry-restore-") }
            #expect(left == [])
        }
    }
}

@Suite("Collections of MongoDB copied on servers", .enabled(if: !TestServer.mongoFamily.isEmpty), .serialized)
struct MongoCollectionCopyTests {
    private func config(_ server: TestServer, username: String? = nil) -> ConnectionConfig {
        ConnectionConfig(
            driver: .mongodb, name: server.label, host: server.host, port: server.port,
            username: username ?? server.username, password: server.password, database: server.database, tlsMode: .disable
        )
    }

    @Test(arguments: TestServer.mongoFamily)
    func indexesAndRulesComeBack(server: TestServer) async throws {
        let connection = try await MongoDriver().connect(config(server))
        let suffix = UUID().uuidString.prefix(8)
        let names = ["berry_orders_\(suffix)", "berry_capped_\(suffix)", "berry_view_\(suffix)"]
        let result: Result<Void, any Error>
        do {
            let validator = BerryDocument.object([("total", .object([("$type", .string("number"))]))])
            let collation = BerryDocument.object([("locale", .string("en")), ("strength", .int(2))])
            func definition(_ type: String, _ options: [(String, BerryDocument)]) -> BerryDocument {
                .object([("type", .string(type)), ("options", .object(options))])
            }
            // The document is older than the rule it breaks.
            _ = try await connection.create(names[0], from: definition("collection", [("collation", collation)]))
            _ = try await connection.write(.insert(collection: names[0], document: .object([("_id", .int(1)), ("code", .string("a"))])))
            _ = try await connection.complete(names[0], from: definition("collection", [("validator", validator)]))
            let indexes: [([(String, BerryDocument)], [(String, BerryDocument)])] = [
                ([("code", .int(1))], [("unique", .bool(true))]),
                ([("z", .int(1)), ("a", .int(-1))], [("partialFilterExpression", .object([("a", .object([("$gt", .int(3))]))]))]),
                ([("at", .int(1))], [("expireAfterSeconds", .int(3600))]),
            ]
            for (keys, options) in indexes {
                _ = try await connection.write(.createIndex(collection: names[0], keys: .object(keys), options: .object(options)))
            }
            _ = try await connection.create(names[1], from: definition("collection", [("capped", .bool(true)), ("size", .int(4096))]))
            _ = try await connection.create(names[2], from: definition("view", [("viewOn", .string(names[0])), ("pipeline", .array([]))]))

            var before: [BerryDocument?] = []
            for name in names { before.append(try await connection.definition(of: name)) }
            guard case .array(let made)? = before[0]?["indexes"] else { throw DataSourceError.queryFailed("no indexes") }
            #expect(made.count == 4)
            try await CollectionCopy.backUpDropAndRestore(names, .document, connection)
            for (name, definition) in zip(names, before) { #expect(try await connection.definition(of: name) == definition) }

            let twin = BerryDocument.object([("_id", .int(2)), ("code", .string("A")), ("total", .int(1))])
            await #expect(throws: DataSourceError.self, "The unique index is back, with its collation") {
                _ = try await connection.write(.insert(collection: names[0], document: twin))
            }
            result = .success(())
        } catch { result = .failure(error) }
        for name in names { _ = try? await connection.write(.dropCollection(collection: name)) }
        await connection.close()
        try result.get()
    }

    /// The user may list the collections and read one of them.
    @Test(arguments: TestServer.mongoFamily)
    func aCollectionTheUserMayNotReadIsNamed(server: TestServer) async throws {
        let admin = try MongoWireClient(config: config(server))
        try await admin.connect()
        let database = server.database ?? "admin", name = "berry_\(UUID().uuidString.prefix(8))"
        func run(_ fields: [(String, BerryDocument)]) async throws { _ = try await admin.runCommand(.object(fields), database: database) }
        func privilege(_ collection: String, _ actions: [String]) -> BerryDocument {
            let resource = BerryDocument.object([("db", .string(database)), ("collection", .string(collection))])
            return .object([("resource", resource), ("actions", .array(actions.map { .string($0) }))])
        }
        let result: Result<Void, any Error>
        do {
            for collection in ["\(name)_open", "\(name)_secret"] {
                try await run([("insert", .string(collection)), ("documents", .array([.object([("_id", .int(1))])]))])
            }
            let privileges = [privilege("", ["listCollections"]), privilege("\(name)_open", ["find", "listIndexes"])]
            try await run([("createRole", .string(name)), ("privileges", .array(privileges)), ("roles", .array([]))])
            try await run([
                ("createUser", .string(name)), ("pwd", .string(server.password)), ("roles", .array([.string(name)])),
            ])
            let reader = try await MongoDriver().connect(config(server, username: name))
            try await CollectionCopy.inBundle { bundle in
                let session = GateTestSessions.dataSource(reader, isProduction: false)
                try await DataSourceBackupService.backup(
                    session: session, collections: ["\(name)_open", "\(name)_secret"], to: bundle, createdAt: ""
                )
                let details = try #require(DataSourceBackupService.details(of: bundle))
                #expect(details.state == .incomplete && details.objects == 1)
                #expect(details.missing.map(\.name) == ["\(name)_secret"])
            }
            await reader.close()
            result = .success(())
        } catch { result = .failure(error) }
        try? await run([("dropUser", .string(name))])
        try? await run([("dropRole", .string(name))])
        for collection in ["\(name)_open", "\(name)_secret"] { try? await run([("drop", .string(collection))]) }
        await admin.close()
        try result.get()
    }
}

@Suite("Collections of Qdrant copied on servers", .enabled(if: !QdrantTestServer.qdrantFamily.isEmpty), .serialized)
struct QdrantCollectionCopyTests {
    @Test(arguments: QdrantTestServer.qdrantFamily)
    func vectorsIndexesAndSearchesAreTheSame(server: QdrantTestServer) async throws {
        let connection = try await QdrantDriver().connect(ConnectionConfig(
            driver: .qdrant, name: "test", host: server.host, port: server.port, tlsMode: .disable
        ))
        let name = "berry_\(UUID().uuidString.prefix(8))", empty = name + "_empty"
        let result: Result<Void, any Error>
        do {
            func send(_ method: String, _ path: String, _ body: String? = nil) async throws -> NSDictionary {
                try await CollectionCopy.http(method, server.host, server.port, "/collections/\(name)\(path)", body)
            }
            _ = try await send("PUT", "", #"""
                {"vectors":{"image":{"size":3,"distance":"Dot"},"parts":{"size":2,"distance":"Cosine","multivector_config":{"comparator":"max_sim"}}},
                 "sparse_vectors":{"words":{}},"hnsw_config":{"m":24},"optimizers_config":{"indexing_threshold":5000},
                 "quantization_config":{"scalar":{"type":"int8","always_ram":true}},"on_disk_payload":true}
                """#)
            _ = try await send("PUT", "/index?wait=true", #"{"field_name":"city","field_schema":"keyword"}"#)
            _ = try await send("PUT", "/index?wait=true", #"{"field_name":"note","field_schema":{"type":"text","tokenizer":"word","lowercase":true}}"#)
            _ = try await send("PUT", "/points?wait=true", #"""
                {"points":[
                 {"id":1,"vector":{"image":[0.1,0.2,0.3],"parts":[[1.0,0.0],[0.0,1.0]],"words":{"indices":[7,4000000001],"values":[0.5,0.25]}},"payload":{"city":"Huế","n":1.5}},
                 {"id":18446744073709551614,"vector":{"image":[0.9,-0.1,0.7]},"payload":{"city":"Hà Nội"}},
                 {"id":"5c56c793-69f3-4fbf-87e6-c4bf54c28c26","vector":{"words":{"indices":[7],"values":[2]}}}]}
                """#)
            try await CollectionCopy.http(
                "PUT", server.host, server.port, "/collections/\(empty)", #"{"vectors":{"size":2,"distance":"Euclid"}}"#
            )
            try await CollectionCopy.http(
                "POST", server.host, server.port, "/collections/aliases",
                #"{"actions":[{"create_alias":{"collection_name":"\#(name)","alias_name":"\#(name)_alias"}}]}"#
            )
            // Without `version`, the number of the operation that wrote a point.
            func search(_ vector: String) async throws -> [NSDictionary] {
                let body = #"{"vector":\#(vector),"limit":10,"with_payload":true,"with_vector":true,"params":{"exact":true}}"#
                let points = try #require(try await send("POST", "/points/search", body)["result"] as? [[String: Any]])
                return points.map { point in point.filter { $0.key != "version" } as NSDictionary }
            }
            let searches = [#"{"name":"image","vector":[0.3,0.1,0.8]}"#, #"{"name":"words","vector":{"indices":[7,4000000001],"values":[1,1]}}"#]
            var found: [[NSDictionary]] = []
            for vector in searches { found.append(try await search(vector)) }
            #expect(found.map(\.count) == [2, 2])
            let before = try await connection.definition(of: name), emptyBefore = try await connection.definition(of: empty)

            try await CollectionCopy.backUpDropAndRestore([name, empty], .vector, connection)

            #expect(CollectionCopy.plain(try await connection.definition(of: name)) == CollectionCopy.plain(before))
            #expect(CollectionCopy.plain(try await connection.definition(of: empty)) == CollectionCopy.plain(emptyBefore))
            for (vector, points) in zip(searches, found) { #expect(try await search(vector) == points) }
            result = .success(())
        } catch { result = .failure(error) }
        for collection in [name, empty] { _ = try? await connection.write(.dropCollection(collection: collection)) }
        await connection.close()
        try result.get()
    }
}

@Suite("Indexes of Elasticsearch copied on servers", .enabled(if: !ElasticsearchTestServer.elasticsearchFamily.isEmpty), .serialized)
struct ElasticsearchIndexCopyTests {
    @Test(arguments: ElasticsearchTestServer.elasticsearchFamily)
    func mappingsSettingsAndIDsAreTheSame(server: ElasticsearchTestServer) async throws {
        let connection = try await ElasticsearchDriver().connect(ConnectionConfig(
            driver: .elasticsearch, name: "test", host: server.host, port: server.port, tlsMode: .disable
        ))
        let name = "berry_\(UUID().uuidString.prefix(8).lowercased())"
        let result: Result<Void, any Error>
        do {
            func send(_ method: String, _ path: String, _ body: String? = nil) async throws -> NSDictionary {
                try await CollectionCopy.http(method, server.host, server.port, "/\(name)\(path)", body)
            }
            _ = try await send("PUT", "", #"""
                {"aliases":{"\#(name)_alias":{}},
                 "settings":{"index":{"number_of_shards":2,"number_of_replicas":0,"refresh_interval":"30s",
                  "analysis":{"analyzer":{"folding":{"type":"custom","tokenizer":"standard","filter":["lowercase","asciifolding"]}}}}},
                 "mappings":{"dynamic":"strict","_routing":{"required":true},"properties":{
                  "embedding":{"type":"dense_vector","dims":3},"title":{"type":"text","analyzer":"folding","fields":{"raw":{"type":"keyword"}}},"at":{"type":"date"},
                  "place":{"properties":{"city":{"type":"keyword"}}}}}}
                """#)
            _ = try await send("PUT", "/_doc/a%2Fb?routing=x%2By&refresh=true", #"{"title":"Huế","embedding":[0.5,-1.5,2],"at":"2026-12-26","place":{"city":"Huế"}}"#)
            _ = try await send("PUT", "/_doc/2?routing=y&refresh=true", #"{"title":"Hà Nội"}"#)
            _ = try await send("PUT", "/_settings", #"{"index":{"blocks":{"write":true}}}"#)
            // Without being asked, a server leaves the vectors out.
            func hits() async throws -> NSArray? {
                let search = try await send("POST", "/_search", #"{"sort":[{"title.raw":"asc"}],"_source":{"exclude_vectors":false}}"#)
                return ((search["hits"] as? NSDictionary)?["hits"] as? NSArray)
            }
            let found = try await hits()
            #expect(found?.count == 2)
            #expect("\(found ?? [])".contains("embedding"))
            let before = try await connection.definition(of: name)

            try await CollectionCopy.backUpDropAndRestore([name], .search, connection)

            #expect(CollectionCopy.plain(try await connection.definition(of: name)) == CollectionCopy.plain(before))
            #expect(try await hits() == found)
            result = .success(())
        } catch { result = .failure(error) }
        _ = try? await connection.write(.dropCollection(collection: name))
        await connection.close()
        try result.get()
    }

    /// The mapping keeps a field out of `_source`, so no search gives it. The
    /// alias is with a newer index by the time of the restore, and stays there.
    @Test(arguments: ElasticsearchTestServer.elasticsearchFamily)
    func whatACopyLacksIsNamed(server: ElasticsearchTestServer) async throws {
        let connection = try await ElasticsearchDriver().connect(ConnectionConfig(
            driver: .elasticsearch, name: "test", host: server.host, port: server.port, tlsMode: .disable
        ))
        let name = "berry_\(UUID().uuidString.prefix(8).lowercased())", newer = name + "_newer", alias = name + "_alias"
        let result: Result<Void, any Error>
        do {
            try await CollectionCopy.http(
                "PUT", server.host, server.port, "/\(name)",
                #"{"aliases":{"\#(alias)":{}},"mappings":{"_source":{"excludes":["secret"]}}}"#
            )
            try await CollectionCopy.http(
                "PUT", server.host, server.port, "/\(name)/_doc/1?refresh=true", #"{"title":"Huế","secret":"x"}"#
            )
            try await CollectionCopy.inBundle { bundle in
                let session = GateTestSessions.dataSource(connection, isProduction: false, kind: .search)
                try await DataSourceBackupService.backup(session: session, collections: [name], to: bundle, createdAt: "")
                let details = try #require(DataSourceBackupService.details(of: bundle))
                #expect(details.state == .incomplete)
                #expect(details.missing.contains { $0.name.contains(name) && ($0.name + $0.reason).contains("secret") })

                _ = try await connection.write(.dropCollection(collection: name))
                try await CollectionCopy.http("PUT", server.host, server.port, "/\(newer)", #"{"aliases":{"\#(alias)":{}}}"#)
                let restored = try await DataSourceBackupService.restore(session: session, from: bundle, presenter: nil)
                #expect(restored.documents == 1 && restored.failed == 0 && restored.refusedCount == 1)
                #expect(restored.refused.first?.contains(newer) == true)
                let owners = try await CollectionCopy.http("GET", server.host, server.port, "/_alias/\(alias)")
                #expect(owners.allKeys as? [String] == [newer])
            }
            result = .success(())
        } catch { result = .failure(error) }
        for index in [name, newer] { _ = try? await connection.write(.dropCollection(collection: index)) }
        await connection.close()
        try result.get()
    }
}
