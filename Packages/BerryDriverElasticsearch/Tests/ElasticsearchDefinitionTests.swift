import BerryDataSourceKit
import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverElasticsearch

@Suite("Elasticsearch indexes made again")
struct ElasticsearchDefinitionTests {
    private static let index = #"""
        {"aliases":{"shop":{}},"mappings":{"dynamic":"strict","properties":{"title":{"type":"text","analyzer":"my"},"at":{"type":"date"}}},
         "settings":{"index":{"uuid":"x","creation_date":"1","provided_name":"things","version":{"created":"9"},"number_of_shards":"2",
          "analysis":{"analyzer":{"my":{"type":"simple"}}},"default_pipeline":"stamp",
          "blocks":{"write":"true","read_only_allow_delete":"true"}}}}
        """#

    private func definition() throws -> BerryDocument {
        let json = try JSONSerialization.jsonObject(with: Data(Self.index.utf8)) as? [String: Any]
        return ElasticsearchWire.definition(fromIndexJSON: try #require(json))
    }

    @Test func aDefinitionLeavesOutWhatTheServerSets() throws {
        let settings = ElasticsearchWire.settings(of: try definition())
        #expect(Set(settings.map(\.name)) == [
            "index.number_of_shards", "index.analysis", "mappings.dynamic", "mappings.properties.title", "mappings.properties.at",
            "aliases.shop",
        ])
        let late = ElasticsearchWire.lateSettings(of: try definition())
        #expect(late.map(\.name) == ["default_pipeline", "blocks"])
        #expect(late.last?.value == .object([("write", .string("true"))]))
    }

    @Test func theRequestHasEverySettingInItsPlace() throws {
        let body = ElasticsearchWire.createBody(ElasticsearchWire.settings(of: try definition()))
        let expected = try JSONSerialization.jsonObject(with: Data(#"""
            {"aliases":{"shop":{}},"mappings":{"dynamic":"strict","properties":{"title":{"type":"text","analyzer":"my"},"at":{"type":"date"}}},
             "settings":{"index":{"number_of_shards":"2","analysis":{"analyzer":{"my":{"type":"simple"}}}}}}
            """#.utf8)) as? NSDictionary
        #expect(body as NSDictionary == expected)
    }

    /// The document as a search returns it, with an id that has a slash.
    @Test func aDocumentGoesBackUnderItsIDAndItsRouting() async throws {
        let server = try LoopbackHTTPStub { _ in .answer(#"{"_id":"a/b ü"}"#) }
        defer { server.stop() }
        let connection = try ElasticsearchConnection(config: ConnectionConfig(
            driver: .elasticsearch, name: "test", host: "127.0.0.1", port: server.port, tlsMode: .disable
        ))
        let hit = try #require(try JSONSerialization.jsonObject(with: Data(
            #"{"_id":"a/b ü","_routing":"r+1","_source":{"name":"ann"}}"#.utf8
        )) as? [String: Any])
        let document = ElasticsearchWire.document(fromHitJSON: hit)
        _ = try await within { try await connection.write(.insert(collection: "things", document: document)) }
        let request = try #require(server.requests.first)
        #expect(request.line.hasPrefix("PUT /things/_doc/a%2Fb%20%C3%BC?"))
        #expect(request.line.contains("routing=r%2B1"))
        #expect(String(decoding: request.body, as: UTF8.self) == #"{"name":"ann"}"#)
    }

    /// Pages of a backup, each with one document, and the bodies of the
    /// searches. `refusal` answers a search that asks for the vectors.
    private func backupPages(
        _ count: Int, refusal: LoopbackHTTPStub.Reply? = nil
    ) async throws -> (documents: Int, asksForVectors: [Bool]) {
        let page = (0..<500).map { #"{"_id":"\#($0)","_source":{"a":1},"sort":[\#($0)]}"# }.joined(separator: ",")
        let server = try LoopbackHTTPStub { request in
            if request.line.contains("/_pit") { return .answer(#"{"id":"p"}"#) }
            if let refusal, String(decoding: request.body, as: UTF8.self).contains("exclude_vectors") { return refusal }
            return .answer(#"{"timed_out":false,"hits":{"hits":[\#(page)]}}"#)
        }
        defer { server.stop() }
        let connection = try ElasticsearchConnection(config: ConnectionConfig(
            driver: .elasticsearch, name: "test", host: "127.0.0.1", port: server.port, tlsMode: .disable
        ))
        let documents = try await within {
            var documents = 0
            var token: String?
            for _ in 0..<count {
                for try await event in connection.query(.esScroll(index: "i", query: .null, pageToken: token, withVectors: true)) {
                    switch event {
                    case .items(let items): documents += items.count
                    case .complete(let stats): token = stats.nextPageToken
                    }
                }
            }
            return documents
        }
        let searches = server.requests.filter { $0.line.contains("/_search") }
        return (documents, searches.map { String(decoding: $0.body, as: UTF8.self).contains(#""exclude_vectors":false"#) })
    }

    /// From 9.2 on a server leaves vectors out unless it is asked for them.
    @Test func everyPageOfABackupAsksForTheVectors() async throws {
        let pages = try await backupPages(2)
        #expect(pages.documents == 1000 && pages.asksForVectors == [true, true])
    }

    @Test func aServerThatDoesNotKnowTheQuestionIsNotAskedAgain() async throws {
        let refusal = LoopbackHTTPStub.Reply.answer(#"{"error":{"reason":"Unknown key for a VALUE_BOOLEAN in [exclude_vectors]."},"status":400}"#, status: 400)
        let pages = try await backupPages(2, refusal: refusal)
        #expect(pages.documents == 1000 && pages.asksForVectors == [true, false, false])
    }

    /// Another failure does not tell that the server has the vectors in its
    /// documents.
    @Test func aFailedPageIsNotReadWithoutItsVectors() async throws {
        let refusal = LoopbackHTTPStub.Reply.answer(#"{"error":{"reason":"all shards failed"},"status":503}"#, status: 503)
        await #expect(throws: DataSourceError.self) { try await backupPages(1, refusal: refusal) }
    }

    @Test func fieldsThatTheIndexDoesNotKeepAreNamed() throws {
        func gaps(_ source: String) throws -> [RefusedSetting] {
            let json = try JSONSerialization.jsonObject(with: Data(#"{"mappings":{"_source":\#(source)}}"#.utf8)) as? [String: Any]
            return ElasticsearchWire.fieldsNotKept(by: ElasticsearchWire.definition(fromIndexJSON: try #require(json)))
        }
        #expect(try gaps(#"{"excludes":["secret","meta.*"]}"#).map(\.name) == ["secret, meta.*"])
        #expect(try gaps(#"{"includes":["title"]}"#).first?.name.contains("title") == true)
        #expect(try gaps("{}").isEmpty)
    }

    /// An alias that another index has by now stays there.
    @Test func anAliasInUseIsLeftOutAndNamed() async throws {
        let server = try LoopbackHTTPStub { request in
            request.line.hasPrefix("GET /_alias/shop") ? .answer(#"{"things-2":{"aliases":{"shop":{}}}}"#) : .answer(#"{"acknowledged":true}"#)
        }
        defer { server.stop() }
        let connection = try ElasticsearchConnection(config: ConnectionConfig(
            driver: .elasticsearch, name: "test", host: "127.0.0.1", port: server.port, tlsMode: .disable
        ))
        let old = try definition()
        let refused = try await within { try await connection.create("things-1", from: old) }
        #expect(refused == [.aliasInUse("shop", by: "things-2")])
        let creation = try #require(server.requests.last)
        #expect(creation.line.hasPrefix("PUT /things-1"))
        #expect(!String(decoding: creation.body, as: UTF8.self).contains("shop"))
    }

    @Test func anAliasThatCannotBeLookedUpIsOnlyNamed() async throws {
        let server = try LoopbackHTTPStub { request in
            request.line.hasPrefix("GET /_alias/shop")
                ? .answer(#"{"error":{"reason":"busy"},"status":500}"#, status: 500) : .answer(#"{"acknowledged":true}"#)
        }
        defer { server.stop() }
        let connection = try ElasticsearchConnection(config: ConnectionConfig(
            driver: .elasticsearch, name: "test", host: "127.0.0.1", port: server.port, tlsMode: .disable
        ))
        let old = try definition()
        let refused = try await within { try await connection.create("things-1", from: old) }
        #expect(refused.map(\.name) == ["aliases.shop"])
        #expect(server.requests.last?.line.hasPrefix("PUT /things-1") == true)
    }

    @Test func aForbiddenReadIsToldFromAFailedOne() async throws {
        let server = try LoopbackHTTPStub { _ in .answer(#"{"error":{"reason":"action is unauthorized"},"status":403}"#, status: 403) }
        defer { server.stop() }
        let connection = try ElasticsearchConnection(config: ConnectionConfig(
            driver: .elasticsearch, name: "test", host: "127.0.0.1", port: server.port, tlsMode: .disable
        ))
        await #expect {
            _ = try await within { try await connection.definition(of: "things") }
        } throws: { error in
            if case DataSourceError.notAllowed = error { true } else { false }
        }
    }
}
